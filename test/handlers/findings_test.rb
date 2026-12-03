# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/sacct_fixtures'
require_relative '../../app/handlers/findings'

class HandlersFindingsTest < Minitest::Test
  include SacctFixtures

  MIB = 1024**2
  GIB = 1024**3

  def mib(count) = count * MIB
  def gib(count) = count * GIB

  # The thresholds with any changed, as a site's settings would give them.
  def rules_with(off: Set.new, from_site: Set.new, **values)
    defaults = OodApi::EfficiencySettings::DEFAULTS.merge(values)
    OodApi::EfficiencySettings::Rules.new(*defaults.values, off, from_site)
  end

  USAGE_DEFAULTS = {
    run: 3600, limit: nil, cores_asked: 1, cores_allocated: nil, cpu_percent: 99, nodes: 1, idle_nodes: nil,
    requested: nil, peak: nil, peak_node: :default, peak_cpu: :default, trusted: nil, note: :default, directive: 'mem',
    gpus: 0,
    gpu_percent: nil, gpu_idle_count: nil, billing: nil, interactive: false, source: 'Slurm accounting',
    step_states: []
  }.freeze

  # A JobUsage with ordinary defaults: one node, one core, a single-task
  # sacct measure, nothing about GPUs. `node_memory_mb` is held for the
  # next findings call, so a test can keep the job's numbers together.
  def usage(state:, node_memory_mb: nil, **given)
    @node_memory_mb = node_memory_mb
    u = USAGE_DEFAULTS.merge(given)
    note = memory_note(u)
    Handlers::JobUsage.new(
      id: '7', owner: 'jesse', name: u[:interactive] ? 'ondemand/sys/dashboard/sys/jupyter' : 'run',
      source: u[:source], state: state, step_states: u[:step_states], completed: state.start_with?('COMPLETED'),
      run_seconds: u[:run], limit_seconds: u[:limit], cores_asked: u[:cores_asked],
      cores_allocated: u[:cores_allocated] || u[:cores_asked], cpu_seconds: cpu_seconds(u),
      cpu_percent: u[:cpu_percent], nodes: u[:nodes], idle_nodes: u[:idle_nodes], memory_requested: u[:requested],
      memory_per_node: u[:requested] && (u[:requested] / u[:nodes]), memory_peak: u[:peak],
      memory_peak_node: peak_node(u, note), memory_peak_cpu: peak_cpu(u, note),
      memory_peak_step_state: nil, memory_trusted: u[:trusted].nil? ? note.nil? : u[:trusted], memory_note: note,
      memory_directive: u[:directive], gpus: u[:gpus], gpu_percent: u[:gpu_percent],
      gpu_idle_count: u[:gpu_idle_count] || gpu_idle_count(u), billing: u[:billing], partition: 'cpu',
      interactive: u[:interactive]
    )
  end

  # sacct on several nodes knows one task's peak, as JobUsage labels it.
  def memory_note(given)
    return given[:note] unless given[:note] == :default

    'one task' if given[:nodes] > 1 && given[:source] != 'Jobstats'
  end

  # As JobUsage gives it: the one node's figure on one node or for one
  # task's peak, an even share of a Jobstats total unless a test says, and
  # unknown for an estimate.
  def peak_node(given, note)
    return given[:peak_node] unless given[:peak_node] == :default
    return nil if note == 'estimate' || given[:peak].nil?

    note.nil? && given[:nodes] > 1 ? given[:peak] / given[:nodes] : given[:peak]
  end

  # As JobUsage gives it: the node's peak over the CPUs on each node, unless a test says.
  def peak_cpu(given, note)
    return given[:peak_cpu] unless given[:peak_cpu] == :default

    node_peak = peak_node(given, note)
    node_peak && (node_peak / (given[:cores_asked].to_f / given[:nodes]))
  end

  def cpu_seconds(given)
    given[:cpu_percent] && (given[:cpu_percent] / 100.0 * given[:cores_asked] * given[:run])
  end

  def gpu_idle_count(given)
    return nil unless given[:gpu_percent]

    given[:gpu_percent].zero? ? given[:gpus] : 0
  end

  # A demo job's usage from the captured sacct rows, the job row taking its
  # TotalCPU from its own row in the steps capture, as usage_rows gives it.
  def demo_usage(id)
    steps = sacct_step_rows.select { |row| row['JobID'].split('.').first == id }
    own, step_rows = steps.partition { |row| row['JobID'] == id }
    job = sacct_job_rows.fetch(id).merge('TotalCPU' => own.first['TotalCPU'])
    Handlers::JobUsage.of(job, step_rows)
  end

  def findings(job_usage, rules: rules_with, node_memory_mb: @node_memory_mb, error_tail: nil, **limits)
    Handlers::Findings.for(job_usage, rules: rules, node_memory_mb: node_memory_mb, error_tail: error_tail, **limits)
  end

  def only(job_usage, **options)
    found = findings(job_usage, **options)
    assert_equal 1, found.size, "expected one finding, got #{found.map(&:rule).inspect}"
    found.first
  end

  def farm_job(state: 'FAILED', req: '48G')
    gib = 1024**3
    row = { 'JobID' => '7', 'State' => state, 'ReqMem' => req, 'ReqCPUS' => '4', 'AllocCPUS' => '4', 'NNodes' => '1',
            'Elapsed' => '02:00:00', 'Timelimit' => '04:00:00', 'ReqTRES' => 'billing=4', 'AllocTRES' => '',
            'Partition' => 'cpu', 'User' => 'u', 'JobName' => 'farm', 'AdminComment' => '',
            'SubmitLine' => "sbatch --mem=#{req} farm.sh", 'TotalCPU' => '07:50:00' }
    [row, lambda { |*steps|
      steps.map do |id, st, bytes|
        { 'JobID' => id, 'State' => st, 'NTasks' => '1', 'MaxRSS' => (bytes * gib).to_s, 'TotalCPU' => '00:01:00' }
      end
    }]
  end

  def test_summed_steps_over_the_request_are_not_an_oom_kill
    row, steps = farm_job
    usage = Handlers::JobUsage.of(row, steps.call(['7.0', 'COMPLETED', 30], ['7.1', 'CANCELLED by 0', 30]))
    refute_includes findings(usage).map(&:rule), 'out_of_memory'
  end

  def stopped_at_the_request(state, last_step_state: 'CANCELLED by 0')
    row, steps = farm_job(state: state)
    Handlers::JobUsage.of(row, steps.call(['7.batch', last_step_state, 48]))
  end

  # Sequential srun steps whose sum passes the request, the last one killed.
  def sequential_oom(script, **limits)
    row, = farm_job(state: 'OUT_OF_MEMORY', req: '4G')
    row['SubmitLine'] = 'sbatch farm.sh'
    steps = [['7.batch', 'FAILED', 0.05], ['7.0', 'COMPLETED', 3.5], ['7.1', 'COMPLETED', 3.5],
             ['7.2', 'OUT_OF_MEMORY', 4]].map do |id, st, g|
      { 'JobID' => id, 'State' => st, 'NTasks' => '1', 'MaxRSS' => (g * GIB).to_i.to_s, 'TotalCPU' => '00:01:00' }
    end
    usage = Handlers::JobUsage.of(row, steps, script_text: script)
    [usage, only(usage, **limits)]
  end

  def test_a_failed_job_with_sequential_steps_sizes_from_the_largest_step
    usage, f = sequential_oom("#SBATCH --mem=4G\n", node_memory_mb: 16_000)
    assert_equal 4 * GIB, usage.memory_peak_node
    assert_equal({ mem: '8G' }, f.suggestion)
    refute_match(/more memory per node/, f.next_step)
  end

  def test_a_failed_per_cpu_job_with_sequential_steps_sizes_from_the_largest_step
    _, f = sequential_oom("#SBATCH --mem-per-cpu=1G\n", max_mem_per_cpu: 4 * GIB, node_memory_mb: 64_000)
    assert_equal({ mem_per_cpu: '2G' }, f.suggestion)
    refute_match(/this needs/, f.next_step)
  end

  def test_the_memory_kill_rule_text_says_the_stopped_step_is_for_a_failed_job
    f = only(stopped_at_the_request('FAILED'))
    assert_match(/a failed job had a step Slurm stopped at or above its memory request/, f.rule_text)
  end

  def test_a_timed_out_job_with_a_stopped_step_at_the_request_is_not_a_memory_kill
    rules = findings(stopped_at_the_request('TIMEOUT')).map(&:rule)
    assert_includes rules, 'out_of_time'
    refute_includes rules, 'out_of_memory'
  end

  def test_a_job_cancelled_by_the_user_with_a_stopped_step_is_not_a_memory_kill
    refute_includes findings(stopped_at_the_request('CANCELLED by 1001')).map(&:rule), 'out_of_memory'
  end

  def test_a_failed_job_with_a_stopped_step_at_the_request_is_a_memory_kill
    assert_includes findings(stopped_at_the_request('FAILED')).map(&:rule), 'out_of_memory'
  end

  def test_a_timed_out_job_with_an_out_of_memory_step_state_is_still_a_memory_kill
    usage = stopped_at_the_request('TIMEOUT', last_step_state: 'OUT_OF_MEMORY')
    assert_includes findings(usage).map(&:rule), 'out_of_memory'
  end

  def test_concurrent_steps_never_advise_below_the_summed_use
    row, steps = farm_job(state: 'COMPLETED')
    usage = Handlers::JobUsage.of(row, steps.call(['7.batch', 'COMPLETED', 20], *(0..3).map do |i|
      ["7.#{i}", 'COMPLETED', 10]
    end))
    refute(findings(usage).any? { |f| f.suggestion.to_s.include?('24G') })
    refute_includes findings(usage).map(&:rule), 'memory_unused'
  end

  def test_the_demo_oom_job_is_found_from_its_step
    f = only(demo_usage('4300019'))
    assert_equal ['out_of_memory', :strong, true], [f.rule, f.strength, f.failure]
    assert_equal({ mem: '1G', mem_per_cpu: '1G' }, f.suggestion) # the dashboard's script isn't visible
    assert_match(/resubmit/i, f.next_step)
  end

  def test_a_job_level_out_of_memory_state_is_found
    assert_equal 'out_of_memory', only(usage(state: 'OUT_OF_MEMORY', requested: mib(256), peak: mib(489), run: 20)).rule
  end

  def test_cuda_out_of_memory_is_not_host_memory
    found = findings(usage(state: 'FAILED', requested: gib(8), peak: gib(1), run: 600),
                     error_tail: 'torch.OutOfMemoryError: CUDA out of memory. Tried to allocate 2.00 GiB')
    assert_equal ['failed'], found.map(&:rule)
  end

  def test_slurmstepd_oom_line_is_found
    tail = 'slurmstepd: error: Detected 1 oom_kill event in StepId=7.batch'
    assert_equal 'out_of_memory',
                 only(usage(state: 'FAILED', requested: gib(8), peak: gib(1), run: 600), error_tail: tail).rule
  end

  # An srun step killed for memory while the script went on to exit 0: the
  # job completed, so it is advice for next time, not a resubmit, and it is
  # never also told it could ask for less.
  # An imperative at the start of a clause, addressed to the assistant or the researcher.
  IMPERATIVE = /(?:\A|[.;:,]\s+|\b(?:so|or|and|then)\s+)
                (?:ask\s(?:for|on|again)|use\sa|run\sit|end\sthe\ssession|start\sthe\ssession|have\sthe\sprogram|
                check\s(?:the|that)|keep\sthe|choose\san|search\sa|offer\sto|replace\sthe|resubmit)\b/ix

  # Every rule's next step, in each variant the builders have.
  def every_next_step
    done = { state: 'COMPLETED', step_states: ['COMPLETED', 'OUT_OF_MEMORY'], trusted: true }
    oom = { state: 'OUT_OF_MEMORY', run: 60 }
    big = { requested: gib(8), peak: gib(8), cores_asked: 2 }
    cases = [
      [oom.merge(requested: gib(2), peak: gib(2))],
      [oom.merge(requested: gib(2), peak: gib(2), interactive: true)],
      [oom.merge(requested: gib(2), peak: gib(2)), { node_memory_mb: 2600 }],
      [oom.merge(requested: gib(2), peak: gib(2), interactive: true), { node_memory_mb: 2600 }],
      [done.merge(requested: gib(4), peak: mib(95), run: 3600)],
      [done.merge(requested: gib(2), peak: gib(2), run: 3600), { node_memory_mb: 2600 }],
      [oom.merge(requested: nil, peak: nil)],
      [oom.merge(big, directive: nil)],
      [oom.merge(big, directive: nil), { max_mem_per_cpu: gib(6) }],
      [oom.merge(big, directive: nil), { max_mem_per_cpu: gib(4) }],
      [oom.merge(big, directive: 'mem-per-cpu'), { max_mem_per_cpu: gib(6) }],
      [oom.merge(big, directive: 'mem-per-cpu'), { max_mem_per_cpu: gib(4) }],
      [oom.merge(big, directive: 'mem-per-cpu'), { max_mem_per_cpu: gib(3) }],
      [oom.merge(big, directive: 'mem-per-cpu', interactive: true), { max_mem_per_cpu: gib(6) }],
      [oom.merge(big, directive: 'mem-per-cpu', interactive: true), { max_mem_per_cpu: gib(4) }],
      [oom.merge(big, directive: 'mem-per-cpu', interactive: true), { max_mem_per_cpu: gib(3) }],
      [done.merge(big, directive: 'mem-per-cpu', run: 60), { max_mem_per_cpu: gib(4) }],
      [{ state: 'TIMEOUT', run: 3600, limit: 3600 }],
      [{ state: 'TIMEOUT', run: 3600, limit: 3600 }, { max_time: 2 * 86_400 }],
      [{ state: 'TIMEOUT', run: 2 * 86_400, limit: 2 * 86_400 }, { max_time: 2 * 86_400 }],
      [{ state: 'COMPLETED', nodes: 4, idle_nodes: 1, cpu_percent: 74, source: 'Jobstats' }],
      [{ state: 'COMPLETED', cores_asked: 16, cpu_percent: 6.25 }],
      [{ state: 'COMPLETED', cores_asked: 4, cpu_percent: 40 }],
      [{ state: 'COMPLETED', gpus: 1, gpu_percent: 0, cpu_percent: 50 }],
      [{ state: 'COMPLETED', requested: gib(8), peak: gib(1), run: 3600 }],
      [{ state: 'COMPLETED', requested: gib(8), peak: gib(1), run: 3600, directive: nil }],
      [{ state: 'COMPLETED', cpu_percent: 99, run: 3600, limit: 4 * 3600 }],
      [{ state: 'TIMEOUT', interactive: true, gpus: 1, gpu_percent: 0, run: 10 * 3600, limit: 10 * 3600 }],
      [{ state: 'TIMEOUT', interactive: true, cores_asked: 8, cpu_percent: 12, run: 4 * 3600 }]
    ]
    cases.flat_map do |given, options|
      options ||= {}
      node = options.delete(:node_memory_mb)
      findings(usage(**given, node_memory_mb: node), node_memory_mb: node, **options).map(&:next_step)
    end
  end

  def test_no_next_step_is_an_instruction_to_anyone
    steps = every_next_step

    assert_operator steps.map(&:itself).uniq.size, :>=, 20
    steps.each { |step| refute_match(IMPERATIVE, step) }
  end

  def test_an_interactive_per_cpu_oom_over_the_cap_reads_cleanly_and_names_no_partition_to_pick
    f = per_cpu_oom(max_mem_per_cpu: gib(6), interactive: true)
    assert_equal "The true memory need is unknown because the session didn't finish. Next time, 6G per CPU on the " \
                 'session form if it has a memory field. The partition allows at most 6G per CPU (this needs 8G), ' \
                 'so more CPUs on the form, or an option with more memory per node, would fit.', f.next_step
  end

  def test_needs_agree_in_number
    steps = every_next_step.join("\n")
    refute_includes steps, 'is needed, or'
    refute_match(/more CPUs, or a partition with more memory per CPU, is needed/, steps)
    assert_includes steps, 'more CPUs, or a partition with more memory per CPU, are needed'
    assert_includes steps, 'A partition with a longer limit, or checkpoints saved by the program so a rerun picks up ' \
                           'where it stopped, is the way forward.'
  end

  def test_next_steps_cover_each_rule
    steps = every_next_step.join("\n")

    ['The script can be edited for that.', 'A resubmit with that change is the next step.',
     'A resubmit there with that change is the next step.', 'more memory per node', 'session form',
     'A resubmit with a longer limit, no longer than 48:00:00, is the next step.',
     'serial program', 'smaller GPU', 'a session without a GPU'].each { |part| assert_includes steps, part }
  end

  def test_a_completed_job_with_an_out_of_memory_step_is_for_next_time
    found = findings(usage(state: 'COMPLETED', step_states: ['COMPLETED', 'OUT_OF_MEMORY'], requested: gib(4),
                           peak: mib(95), trusted: true, run: 3600, cpu_percent: 99))
    assert_equal ['out_of_memory'], found.map(&:rule)
    f = found.first
    assert_equal({ mem: '6G' }, f.suggestion)
    assert_match(/step ran out of memory/i, f.summary)
    assert_match(/\AFor next time, --mem=6G is the request to make/, f.next_step)
    assert_match(/The script can be edited for that\.\z/, f.next_step)
    refute_match(/resubmit|didn't finish/i, f.next_step)
  end

  def test_a_completed_job_with_a_memory_kill_line_gets_no_memory_cut
    tail = 'slurmstepd: error: Detected 1 oom_kill event in StepId=7.0'
    found = findings(usage(state: 'COMPLETED', requested: gib(8), peak: gib(1), trusted: true, run: 3600,
                           cpu_percent: 99), error_tail: tail)
    assert_equal ['out_of_memory'], found.map(&:rule)
    refute_match(/resubmit/i, found.first.next_step)
  end

  def test_oom_beyond_the_node_points_at_another_partition
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(2), peak: gib(2), run: 60), node_memory_mb: 2600)
    assert_match(/partition with more memory/i, f.next_step)
    assert_match(/would ask for about 4G/, f.next_step)
  end

  def test_oom_suggestion_uses_mem_per_cpu_when_the_job_did
    f = only(usage(state: 'OUT_OF_MEMORY', requested: mib(1024), peak: mib(1024), run: 60, cores_asked: 4,
                   directive: 'mem-per-cpu'))
    assert_equal({ mem_per_cpu: '600M' }, f.suggestion)
  end

  # sbatch refuses --mem alongside --mem-per-gpu, so a job that asked per
  # GPU is told a size per GPU, and never a --mem one.
  def test_oom_suggestion_is_per_gpu_when_the_job_asked_that_way
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(16), peak: gib(16), run: 60, gpus: 2,
                   directive: 'mem-per-gpu'))
    assert_equal({ mem_per_gpu: '16G' }, f.suggestion) # 8G per GPU: max(8G × 1.5, 8G × 2)
    assert_match(/requested 8G per GPU \(--mem-per-gpu\)/, f.evidence)
    assert_match(/--mem-per-gpu=16G/, f.next_step)
    refute_match(/--mem=/, f.next_step)
  end

  def test_memory_unused_is_per_gpu_when_the_job_asked_that_way
    f = findings(usage(state: 'COMPLETED', requested: gib(32), peak: gib(4), trusted: true, gpus: 2, gpu_percent: 90,
                       directive: 'mem-per-gpu')).find { |found| found.rule == 'memory_unused' }
    assert_equal({ mem_per_gpu: '3G' }, f.suggestion) # 2G per GPU × 1.2
    assert_match(/--mem-per-gpu=3G/, f.next_step)
  end

  def test_oom_with_an_unknown_directive_gives_both_forms_and_says_to_replace
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(8), peak: gib(8), run: 60, cores_asked: 4, directive: nil))
    assert_equal({ mem: '16G', mem_per_cpu: '4G' }, f.suggestion) # max(8G x 1.5, 8G x 2); per CPU max(3G, 4G)
    assert_match(/--mem=16G \(or --mem-per-cpu=4G if the script asks per CPU\)/, f.next_step)
    assert_match(/The script's existing memory line should be replaced, not added to\./, f.next_step)
    refute_match(/mem-per-gpu/, f.next_step)
  end

  def test_unknown_directive_without_a_per_cpu_figure_gives_mem_only_with_the_replace_line
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(8), peak: gib(8), run: 60, cores_asked: 0, directive: nil))
    assert_equal ['mem'], f.suggestion.keys.map(&:to_s)
    refute_match(/--mem-per-cpu/, f.next_step)
    assert_match(/The script's existing memory line should be replaced/, f.next_step)
  end

  def test_memory_unused_with_an_unknown_directive_gives_both_forms
    f = findings(usage(state: 'COMPLETED', requested: gib(48), peak: gib(8), trusted: true, cores_asked: 4,
                       directive: nil)).find { |found| found.rule == 'memory_unused' }
    assert_equal({ mem: '10G', mem_per_cpu: '3G' }, f.suggestion) # 8G x 1.2; 2G per CPU x 1.2
    assert_match(/--mem=10G \(or --mem-per-cpu=3G if the script asks per CPU\) still leaves room/, f.next_step)
    assert_match(/not added to\. The script can be edited/, f.next_step)
    refute_match(/mem-per-gpu/, f.next_step)
  end

  def test_a_known_mem_directive_keeps_the_plain_wording
    f = findings(usage(state: 'COMPLETED', requested: gib(48), peak: gib(8), trusted: true, cores_asked: 4,
                       directive: 'mem')).find { |found| found.rule == 'memory_unused' }
    assert_equal({ mem: '10G' }, f.suggestion)
    assert_equal 'For next time, --mem=10G still leaves room above the peak. The script can be edited for that.',
                 f.next_step
  end

  def test_mem_per_gpu_without_a_gpu_count_gets_no_memory_suggestion
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(16), peak: gib(16), run: 60, directive: 'mem-per-gpu'))
    assert_empty f.suggestion
    assert_match(/\(--mem-per-gpu\)/, f.evidence)
    refute_match(/--mem=/, f.next_step)
    assert_empty(findings(usage(state: 'COMPLETED', requested: gib(32), peak: gib(4), trusted: true,
                                directive: 'mem-per-gpu')).select { |found| found.rule == 'memory_unused' })
  end

  def test_demo_align_reads_gets_memory_and_time_but_not_cores
    rules = findings(demo_usage('4300073')).map { |f| [f.rule, f.strength] }
    assert_equal [['memory_unused', :plain], ['time_unused', :plain]], rules
    f = findings(demo_usage('4300073')).first
    assert_equal({ mem: '100M' }, f.suggestion)
    assert_match(/next time/i, f.next_step)
    refute_match(/resubmit/i, f.next_step)
    assert_match(/70%.*defaults, from Jobstats/, f.rule_text)
    assert_match(/rounded up by ood-api/, f.rule_text)
  end

  def test_demo_train_model_gpu_is_strong_with_no_cpu_finding
    # 4300072: CPU near 0%, GPU 0% from Jobstats, 6:20 of 2:00:00, batch MaxRSS 5529600 of 512M
    rules = findings(demo_usage('4300072')).map { |f| [f.rule, f.strength] }
    assert_equal [['gpu_unused', :strong]], rules
    refute_includes rules.map(&:first), 'did_not_run'
  end

  def test_multi_node_oom_suggestion_is_per_node
    f = only(usage(state: 'OUT_OF_MEMORY', nodes: 2, requested: gib(8), peak: gib(4), run: 60, node_memory_mb: 16_000))
    assert_equal({ mem: '8G' }, f.suggestion) # 4G per node: max(4G × 1.5, 4G per node × 2) = 8G per node
  end

  def test_multi_node_jobstats_memory_is_cut_from_the_largest_node
    f = only(usage(state: 'COMPLETED', nodes: 2, requested: gib(32), peak: gib(11), peak_node: gib(10),
                   source: 'Jobstats'))
    assert_equal ['memory_unused', { mem: '12G' }], [f.rule, f.suggestion]
    assert_match(/about 63%/, f.summary)
  end

  def test_a_cancelled_step_under_the_request_on_each_node_is_not_out_of_memory
    assert_empty findings(usage(state: 'CANCELLED BY 0', nodes: 2, requested: gib(32), peak: gib(19),
                                peak_node: mib(9728), source: 'Jobstats', step_states: ['CANCELLED BY 0'], run: 60))
    assert_empty findings(usage(state: 'CANCELLED BY 0', requested: gib(8), peak: gib(2),
                                step_states: ['CANCELLED BY 0'], run: 60))
  end

  def test_a_job_that_did_no_work_gets_no_shrink_advice
    found = findings(usage(state: 'COMPLETED', cores_asked: 16, cpu_percent: 0.5, run: 400, limit: 24 * 3600,
                           requested: gib(32), peak: gib(1), trusted: true))
    assert_equal ['did_not_run'], found.map(&:rule)
  end

  def test_summaries_use_whole_percents_and_spoken_times
    found = findings(demo_usage('4300073'))
    assert_match(/about 15% of the memory/, found.first.summary)
    assert_match(/about 6 minutes of its 30-minute limit/, found.last.summary)
  end

  def test_untrusted_memory_never_suggests_less
    assert_empty findings(usage(state: 'COMPLETED', requested: gib(8), peak: gib(1), run: 3600, cpu_percent: 95,
                                trusted: false))
  end

  def test_unfinished_jobs_get_no_next_time_findings
    ['FAILED', 'CANCELLED', 'PREEMPTED'].each do |state|
      assert_empty(findings(usage(state: state, cores_asked: 16, cpu_percent: 5, run: 600, limit: 24 * 3600,
                                  requested: gib(32), peak: gib(1), trusted: true)).reject(&:failure))
    end
  end

  def test_gpu_job_without_measurement_gets_no_gpu_finding
    found = findings(usage(state: 'COMPLETED', gpus: 1, gpu_percent: nil, cpu_percent: 50, run: 3600))
    assert_empty(found.select { |f| f.rule == 'gpu_unused' })
  end

  def test_cores_thresholds_and_serial_advice
    assert_equal :plain, only(usage(state: 'COMPLETED', cores_asked: 4, cpu_percent: 70, run: 3600)).strength
    f = only(usage(state: 'COMPLETED', cores_asked: 16, cpu_percent: 6.25, run: 3600))
    assert_equal :strong, f.strength
    assert_match(/about 1 of the 16 cores/, f.summary)
    assert_equal({ cpus: 1 }, f.suggestion)
  end

  # About 1.5 of 4 cores is not a serial program: one core would be less
  # than it used, and with a shorter limit the next run would time out.
  def test_a_job_using_about_one_and_a_half_cores_is_not_called_serial
    f = only(usage(state: 'COMPLETED', cores_asked: 4, cpu_percent: 37.5, run: 3600))
    assert_equal 'cores_unused', f.rule
    assert_empty f.suggestion
    refute_match(/serial/, f.next_step)
  end

  def test_a_session_using_about_one_and_a_half_cores_gets_no_cores_note
    assert_empty findings(usage(state: 'TIMEOUT', interactive: true, cores_asked: 4, cpu_percent: 37.5,
                                run: 4 * 3600))
  end

  def test_cores_used_counts_part_cores
    f = only(usage(state: 'COMPLETED', cores_asked: 4, cpu_percent: 40, run: 3600))
    assert_match(/about 2 of the 4 cores/, f.summary)
    assert_empty f.suggestion
  end

  def test_hyperthread_allocation_is_not_counted_against_the_job
    assert_empty findings(usage(state: 'COMPLETED', cores_asked: 1, cores_allocated: 2, cpu_percent: 99, run: 3600))
  end

  def test_an_idle_node_is_did_not_run
    assert_equal 'did_not_run', only(usage(state: 'COMPLETED', nodes: 4, idle_nodes: 1, cpu_percent: 74, run: 3600,
                                           source: 'Jobstats')).rule
  end

  def test_short_jobs_are_not_judged_but_failures_are
    assert_empty findings(usage(state: 'COMPLETED', cores_asked: 16, cpu_percent: 5, run: 120))
    assert_equal ['out_of_time'], findings(usage(state: 'TIMEOUT', run: 120)).map(&:rule)
  end

  def test_a_timeout_at_the_partitions_longest_limit_is_not_offered_more_time
    f = only(usage(state: 'TIMEOUT', run: 2 * 86_400, limit: 2 * 86_400), max_time: 2 * 86_400)
    assert_match(/already had the partition's longest limit \(48:00:00\)/, f.next_step)
    assert_match(/checkpoints/, f.next_step)
    assert_match(/partition with a longer limit/, f.next_step)
    refute_match(/resubmit|needs more time/i, f.next_step)
  end

  def test_a_timeout_below_the_longest_limit_is_offered_no_more_than_it
    f = only(usage(state: 'TIMEOUT', run: 3600, limit: 3600), max_time: 2 * 86_400)
    assert_match(/up to the partition's longest limit of 48:00:00/, f.next_step)
    assert_match(/A resubmit with a longer limit, no longer than 48:00:00, is the next step\.\z/, f.next_step)
  end

  def test_a_timeout_with_no_known_longest_limit_is_as_before
    f = only(usage(state: 'TIMEOUT', run: 3600, limit: 3600))
    assert_equal 'It needs more time, or the program could save checkpoints so a rerun picks up where it stopped. ' \
                 'A resubmit with a longer limit is the next step.', f.next_step
  end

  def per_cpu_oom(max_mem_per_cpu:, **given)
    only(usage(state: 'OUT_OF_MEMORY', requested: gib(8), peak: gib(8), run: 60, cores_asked: 2,
               directive: 'mem-per-cpu', **given), max_mem_per_cpu: max_mem_per_cpu)
  end

  def test_per_cpu_oom_with_a_cap_above_the_request_is_capped
    f = per_cpu_oom(max_mem_per_cpu: gib(6))
    assert_equal({ mem_per_cpu: '6G' }, f.suggestion)
    assert_match(/The next request should be --mem-per-cpu=6G/, f.next_step)
    assert_match(/the partition allows at most 6G per CPU \(this needs 8G\)/, f.next_step)
    assert_match(/more CPUs/, f.next_step)
  end

  def test_per_cpu_oom_already_at_the_cap_asks_for_more_cpus
    f = per_cpu_oom(max_mem_per_cpu: gib(4))
    assert_equal({ mem_per_cpu: '4G', cpus: 4 }, f.suggestion)
    refute_match(/The next request should be --mem-per-cpu=4G/, f.next_step)
    assert_match(/already asks for the partition's most memory per CPU \(4G\)/, f.next_step)
    assert_match(%r{--mem-per-cpu=4G with --ntasks/--cpus-per-task giving at least 4 CPUs, or a partition},
                 f.next_step)
    assert_match(/A resubmit with that change is the next step\.\z/, f.next_step)
  end

  def test_per_cpu_oom_with_a_cap_below_the_request_sizes_the_cpus_at_the_cap
    f = per_cpu_oom(max_mem_per_cpu: gib(3))
    assert_equal({ mem_per_cpu: '3G', cpus: 6 }, f.suggestion)
    assert_operator gib(3) * f.suggestion[:cpus], :>, gib(8)
    assert_match(/The job asks for 4G per CPU, more than the partition's most \(3G per CPU\), so the request needs /,
                 f.next_step)
    assert_match(%r{--mem-per-cpu=3G with --ntasks/--cpus-per-task giving at least 6 CPUs}, f.next_step)
    refute_match(/--mem-per-cpu=4G/, f.next_step)
  end

  def test_per_cpu_oom_with_a_smaller_cap_needs_more_cpus
    f = per_cpu_oom(max_mem_per_cpu: gib(2))
    assert_equal({ mem_per_cpu: '2G', cpus: 8 }, f.suggestion)
    assert_operator gib(2) * f.suggestion[:cpus], :>, gib(8)
  end

  def test_an_interactive_per_cpu_oom_at_the_cap_points_at_the_session_form
    f = per_cpu_oom(max_mem_per_cpu: gib(4), interactive: true)
    assert_match(/session already asks for the partition's most memory per CPU \(4G\)/, f.next_step)
    assert_match(/at least 4 CPUs on the session form/, f.next_step)
    refute_match(/resubmit/i, f.next_step)
    refute_includes f.next_step, Handlers::Findings::EDIT_NOTE
  end

  def test_an_interactive_per_cpu_oom_below_the_cap_names_the_real_cap
    f = per_cpu_oom(max_mem_per_cpu: gib(3), interactive: true)
    assert_match(/session asks for 4G per CPU, more than the partition's most \(3G per CPU\)/, f.next_step)
    assert_match(/at least 6 CPUs on the session form/, f.next_step)
  end

  def test_a_completed_per_cpu_oom_at_the_cap_offers_the_edit
    f = per_cpu_oom(max_mem_per_cpu: gib(4), state: 'COMPLETED', step_states: ['COMPLETED', 'OUT_OF_MEMORY'])
    assert_equal({ mem_per_cpu: '4G', cpus: 4 }, f.suggestion)
    assert_match(/\AFor next time, /, f.next_step)
    assert_includes f.next_step, Handlers::Findings::EDIT_NOTE
  end

  def test_per_cpu_oom_under_the_cap_is_unchanged
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(8), peak: gib(8), run: 60, cores_asked: 2,
                   directive: 'mem-per-cpu'), max_mem_per_cpu: gib(16))
    assert_equal({ mem_per_cpu: '8G' }, f.suggestion)
    refute_match(/allows at most/, f.next_step)
  end

  def test_unknown_directive_oom_caps_the_per_cpu_form_only
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(8), peak: gib(8), run: 60, cores_asked: 2,
                   directive: nil), max_mem_per_cpu: gib(6))
    assert_equal({ mem: '16G', mem_per_cpu: '6G' }, f.suggestion)
    assert_match(/--mem=16G \(or --mem-per-cpu=6G/, f.next_step)
    assert_match(/allows at most 6G per CPU \(this needs 8G\)/, f.next_step)
    assert_operator f.next_step.index('allows at most'), :<, f.next_step.index("The script's existing memory")
  end

  def test_unknown_directive_oom_at_the_cap_offers_no_per_cpu_size_that_died
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(8), peak: gib(8), run: 60, cores_asked: 2, directive: nil),
             max_mem_per_cpu: gib(4))
    assert_equal({ mem: '16G' }, f.suggestion)
    refute_match(/--mem-per-cpu/, f.next_step)
  end

  def test_unknown_directive_evidence_names_no_flag
    f = only(usage(state: 'OUT_OF_MEMORY', requested: gib(10), peak: gib(10), run: 60, cores_asked: 2, directive: nil))
    assert_match(/requested 10G, peak/, f.evidence)
    refute_match(/\(--mem\)/, f.evidence)
  end

  def test_a_job_that_never_started_gets_no_findings
    assert_empty findings(usage(state: 'CANCELLED BY 1000', run: 0, cpu_percent: nil))
  end

  def test_time_suggestion_rounds_up_to_fifteen_minutes
    f = only(usage(state: 'COMPLETED', cpu_percent: 99, run: 380, limit: 4 * 3600))
    assert_equal ['time_unused', :strong, { time: '0:15:00' }], [f.rule, f.strength, f.suggestion]
    assert_empty f.unused
  end

  def test_interactive_session_rules_only
    f = only(usage(state: 'TIMEOUT', interactive: true, cores_asked: 8, cpu_percent: 12, run: 4 * 3600))
    assert_equal ['idle_session', :plain], [f.rule, f.strength]
    assert_match(/Number of cores/, f.next_step)
    refute_match(/resubmit|script/i, f.next_step)
  end

  def test_off_switch_and_site_values_are_named
    rules = rules_with(off: Set['time_unused'], cpu_strong: 50, from_site: Set[:cpu_strong])
    assert_empty findings(usage(state: 'COMPLETED', cpu_percent: 99, run: 380, limit: 4 * 3600), rules: rules)
    assert_match(/this site's setting/,
                 only(usage(state: 'COMPLETED', cores_asked: 4, cpu_percent: 40, run: 3600), rules: rules).rule_text)
  end

  # Only the headroom is the site's, so only the headroom is credited to it.
  def test_credit_names_the_site_only_for_what_the_site_set
    rules = rules_with(memory_headroom: 1.3, time_headroom: 1.3, from_site: Set[:memory_headroom, :time_headroom])
    found = findings(usage(state: 'COMPLETED', requested: gib(8), peak: gib(1), trusted: true, run: 3600,
                           limit: 24 * 3600), rules: rules)
    memory = found.find { |f| f.rule == 'memory_unused' }.rule_text
    assert_match(/70% of the request \(the defaults, from Jobstats\)/, memory)
    assert_match(/headroom × 1\.3 \(this site's setting\)/, memory)
    time = found.find { |f| f.rule == 'time_unused' }.rule_text
    assert_match(/10% ranks higher \(the defaults, from Jobstats\)/, time)
    assert_match(/run time × 1\.3 \(this site's setting\)/, time)
  end

  # Strength orders findings; written in the rule text, the model turned it
  # into headings such as "Unused time (Plain)".
  def test_rule_texts_never_name_a_strength
    found = findings(usage(state: 'COMPLETED', cores_asked: 16, cpu_percent: 5, run: 3600, requested: gib(32),
                           peak: gib(1), trusted: true, limit: 48 * 3600))
    found += findings(usage(state: 'COMPLETED', gpus: 1, gpu_percent: 0, run: 3600, limit: 2 * 3600))
    found << only(usage(state: 'TIMEOUT', interactive: true, gpus: 1, gpu_percent: 0, run: 10 * 3600,
                        limit: 10 * 3600))
    assert_equal ['cores_unused', 'gpu_unused', 'idle_session', 'memory_unused', 'time_unused'],
                 found.map(&:rule).uniq.sort
    found.each { |f| refute_match(/\b(strong|plain)\b/i, f.rule_text, f.rule) }
  end

  # One idle GPU is flagged whatever the average, so the rule says so first.
  def test_gpu_rule_text_puts_an_idle_gpu_before_the_average_bar
    f = only(usage(state: 'COMPLETED', gpus: 4, gpu_percent: 50, gpu_idle_count: 1, run: 3600, limit: 4000))
    assert_equal 'gpu_unused', f.rule
    assert f.rule_text.start_with?('GPU unused: any GPU at 0%, or GPU use at or under 15%, ranks higher; ' \
                                   'GPU use at or under 25% also counts'), f.rule_text
  end

  def test_wording_says_unused_never_wasted
    all = findings(usage(state: 'COMPLETED', cores_asked: 16, cpu_percent: 5, run: 3600, requested: gib(32),
                         peak: gib(1), trusted: true, limit: 48 * 3600))
    all.each { |f| refute_match(/wast/i, [f.summary, f.next_step].join) }
  end

  # -n 17 --mem-per-cpu=4G over two nodes: node a has 1 CPU and used 3.5G,
  # node b has 16 CPUs and used 16G, so the busiest per CPU is 3.5G.
  def uneven_per_cpu_job(state: 'COMPLETED', **given)
    usage(state: state, source: 'Jobstats', nodes: 2, cores_asked: 17, requested: 68 * GIB,
          peak: 19.5 * GIB, peak_node: 16 * GIB, peak_cpu: (3.5 * GIB), directive: 'mem-per-cpu', **given)
  end

  def test_per_cpu_peak_is_the_busiest_node_per_cpu_and_gives_no_shrink_below_the_request
    job = uneven_per_cpu_job
    assert_nil(findings(job).find { |f| f.rule == 'memory_unused' })
  end

  def test_per_cpu_out_of_memory_grows_from_the_busiest_node_per_cpu
    job = uneven_per_cpu_job(state: 'OUT_OF_MEMORY', peak_cpu: 3.9 * GIB)
    found = findings(job).find { |f| f.rule == 'out_of_memory' }
    assert_equal({ mem_per_cpu: '8G' }, found.suggestion)
  end

  def test_per_cpu_with_unknown_per_cpu_peak_gives_no_shrink
    assert_nil(findings(uneven_per_cpu_job(peak_cpu: nil)).find { |f| f.rule == 'memory_unused' })
  end

  def test_even_nodes_per_cpu_advice_is_unchanged
    job = usage(state: 'COMPLETED', source: 'Jobstats', nodes: 2, cores_asked: 16, requested: 64 * GIB,
                peak: 8 * GIB, directive: 'mem-per-cpu')
    found = findings(job).find { |f| f.rule == 'memory_unused' }
    assert_equal({ mem_per_cpu: '700M' }, found.suggestion)
  end

  def failed_job(exit_code, **given)
    usage(state: 'FAILED', run: 0, **given).tap { |job| job.exit_code = exit_code }
  end

  def test_a_failed_job_gives_its_exit_code
    f = only(failed_job('2:0'))

    assert_equal 'failed', f.rule
    assert f.failure
    assert_equal 'It failed with exit code 2.', f.summary
    assert_equal 'State FAILED, ExitCode 2:0. Ran 0:00:00.', f.evidence
    assert_equal 'The end of its output and error files usually says why.', f.next_step
  end

  def test_a_failed_job_killed_by_a_signal_says_so
    assert_equal 'It failed: killed by signal 9 (KILL).', only(failed_job('0:9')).summary
  end

  def test_a_failed_job_with_no_exit_code_says_only_that_it_failed
    assert_equal 'It failed.', only(failed_job('0:0')).summary
    assert_equal 'It failed.', only(failed_job(nil)).summary
  end

  def test_a_job_that_ran_out_of_memory_is_not_also_said_to_have_failed
    job = failed_job('0:125', step_states: ['OUT_OF_MEMORY'])

    assert_equal ['out_of_memory'], findings(job).map(&:rule)
  end

  def test_a_failed_session_and_other_endings_are_not_failures
    assert_empty findings(failed_job('1:0', interactive: true)).map(&:rule) & ['failed']
    ['CANCELLED by 1000', 'NODE_FAIL', 'TIMEOUT', 'COMPLETED'].each do |state|
      refute_includes findings(usage(state: state, run: 0)).map(&:rule), 'failed'
    end
  end

  def test_a_memory_kill_rules_out_failed_even_with_out_of_memory_off
    job = failed_job('0:125', step_states: ['OUT_OF_MEMORY'])

    assert_empty findings(job, rules: rules_with(off: Set['out_of_memory']))
  end

  def test_a_site_can_turn_the_failed_rule_off
    assert_empty findings(failed_job('2:0'), rules: rules_with(off: Set['failed']))
  end
end

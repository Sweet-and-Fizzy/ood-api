# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/sacct_fixtures'
require 'base64'
require 'zlib'
require_relative '../../app/handlers/jobstats'

class HandlersJobstatsTest < Minitest::Test
  include SacctFixtures

  def summary(hash)
    "JS1:#{Base64.strict_encode64(Zlib.gzip(JSON.generate(hash)))}"
  end

  def node(extra = {})
    { cpus: 1, total_time: 1.0, total_memory: 1, used_memory: 1 }.merge(extra)
  end

  def test_decodes_the_demo_align_reads_summary
    data = Handlers::Jobstats.decode(fixture_admin_comment('4300073'))
    first = data[:nodes].values.first
    assert_equal 1, first[:cpus]
    assert_operator first[:memory_used], :<, first[:memory_total]
    assert_kind_of Integer, data[:run_seconds]
  end

  def test_decodes_gpu_utilization_by_index
    data = Handlers::Jobstats.decode(fixture_admin_comment('4300072'))
    assert_equal [0.0], data[:nodes].values.first[:gpu_utilization].values
    assert_equal 1, data[:gpus]
  end

  def test_cpu_summary_without_gpu_keys_is_accepted
    data = Handlers::Jobstats.decode(summary(nodes: { 'c1' => node }, total_time: 1))
    assert_nil data[:gpus]
    assert_equal({}, data[:nodes]['c1'][:gpu_utilization])
  end

  def test_extra_keys_are_ignored
    extra = summary(nodes: { 'c1' => node(sm_util_percent_avg: 3) }, total_time: 1, version: 2)
    assert Handlers::Jobstats.decode(extra)
  end

  def test_rejects_other_text
    assert_nil Handlers::Jobstats.decode('reviewed by staff')
    assert_nil Handlers::Jobstats.decode(nil)
    assert_nil Handlers::Jobstats.decode('JS1:not base64!')
  end

  def test_never_raises_on_odd_input
    [42, [], {}, "JS1:\xFF\xFE".b, "JS1:\xFF".dup.force_encoding('UTF-8'), '', 'JS1:'].each do |input|
      assert_nil Handlers::Jobstats.decode(input)
    end
  end

  def test_rejects_truncated_gzip
    gz = Zlib.gzip(JSON.generate(nodes: { 'c1' => node }, total_time: 1))
    assert_nil Handlers::Jobstats.decode("JS1:#{Base64.strict_encode64(gz[0, gz.bytesize - 6])}")
  end

  def test_rejects_invalid_utf8_json
    gz = Zlib.gzip("{\"nodes\":{},\"total_time\":1,\"x\":\"\xFF\"}")
    assert_nil Handlers::Jobstats.decode("JS1:#{Base64.strict_encode64(gz)}")
  end

  def test_rejects_lowercased_base64
    assert_nil Handlers::Jobstats.decode(fixture_admin_comment('4300073').downcase.sub('js1:', 'JS1:'))
  end

  def padded_summary(bytes)
    json = JSON.generate(nodes: { 'c1' => node }, total_time: 1)
    "JS1:#{Base64.strict_encode64(Zlib.gzip(json + (' ' * (bytes - json.bytesize))))}"
  end

  def test_refuses_a_summary_larger_than_the_limit
    assert_nil Handlers::Jobstats.decode(padded_summary(Handlers::Jobstats::MAX_BYTES + 1))
  end

  def test_accepts_a_summary_of_exactly_the_limit
    assert Handlers::Jobstats.decode(padded_summary(Handlers::Jobstats::MAX_BYTES))
  end

  def test_reads_only_the_first_gzip_member
    first = Zlib.gzip(JSON.generate(nodes: { 'c1' => node }, total_time: 1))
    second = Zlib.gzip(' ' * (Handlers::Jobstats::MAX_BYTES + 1))
    data = Handlers::Jobstats.decode("JS1:#{Base64.strict_encode64(first + second)}")
    assert_equal ['c1'], data[:nodes].keys
  end

  def test_empty_nodes_decode_to_no_nodes
    assert_equal({ run_seconds: 1, gpus: nil, nodes: {} }, Handlers::Jobstats.decode(summary(nodes: {}, total_time: 1)))
  end

  def test_rejects_json_of_the_wrong_shape
    assert_nil Handlers::Jobstats.decode("JS1:#{Base64.strict_encode64(Zlib.gzip('[1,2]'))}")
    assert_nil Handlers::Jobstats.decode(summary(nodes: { 'c1' => node.except(:used_memory) }, total_time: 1))
    assert_nil Handlers::Jobstats.decode(summary(nodes: { 'c1' => node(cpus: '1') }, total_time: 1))
    assert_nil Handlers::Jobstats.decode(summary(nodes: [], total_time: 1))
    assert_nil Handlers::Jobstats.decode(summary(nodes: { 'c1' => node }, total_time: 'x'))
    assert_nil Handlers::Jobstats.decode(summary(nodes: { 'c1' => node }))
  end
end

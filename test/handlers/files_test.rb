# frozen_string_literal: true

require 'timeout'
require 'open3'
require_relative '../test_helper'
require_relative '../../app/handlers/files'

class HandlersFilesTest < Minitest::Test
  def setup
    @test_dir = File.join(Dir.tmpdir, "ood-handler-test-#{Process.pid}-#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(@test_dir)
  end

  def teardown
    FileUtils.rm_rf(@test_dir)
  end

  # list — directory entries

  def test_list_returns_children_for_directory
    FileUtils.touch(File.join(@test_dir, 'a.txt'))
    FileUtils.touch(File.join(@test_dir, 'b.txt'))

    result = Handlers::Files.list(path: @test_dir)

    assert_kind_of Array, result
    names = result.map { |p| p.basename.to_s }
    assert_includes names, 'a.txt'
    assert_includes names, 'b.txt'
  end

  def test_list_returns_the_entry_for_a_single_file
    file_path = File.join(@test_dir, 'single.txt')
    File.write(file_path, 'hello')

    result = Handlers::Files.list(path: file_path)

    assert_kind_of Handlers::Files::Entry, result
    assert_equal 'single.txt', result.basename.to_s
    assert_equal 5, result.stat.size
  end

  def test_list_raises_not_found_for_missing_path
    assert_raises(Handlers::NotFoundError) do
      Handlers::Files.list(path: File.join(@test_dir, 'nope'))
    end
  end

  def test_list_raises_forbidden_for_disallowed_path
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.list(path: '/etc/passwd')
    end
  end

  # read

  def test_read_returns_content
    file_path = File.join(@test_dir, 'read.txt')
    File.write(file_path, 'content here')

    result = Handlers::Files.read(path: file_path)

    assert_equal 'content here', result
  end

  def test_read_raises_not_found
    assert_raises(Handlers::NotFoundError) do
      Handlers::Files.read(path: File.join(@test_dir, 'missing.txt'))
    end
  end

  def test_read_raises_validation_error_for_directory
    assert_raises(Handlers::ValidationError) do
      Handlers::Files.read(path: @test_dir)
    end
  end

  # write

  def test_write_creates_file
    file_path = File.join(@test_dir, 'new.txt')

    result = Handlers::Files.write(path: file_path, content: 'hello')

    assert_kind_of Pathname, result
    assert_equal 'hello', File.read(file_path)
  end

  def test_write_overwrites_existing
    file_path = File.join(@test_dir, 'exist.txt')
    File.write(file_path, 'old')

    Handlers::Files.write(path: file_path, content: 'new')

    assert_equal 'new', File.read(file_path)
  end

  def test_write_creates_parent_directories
    file_path = File.join(@test_dir, 'sub', 'deep', 'file.txt')

    Handlers::Files.write(path: file_path, content: 'deep')

    assert_equal 'deep', File.read(file_path)
  end

  def test_write_raises_validation_error_for_directory
    assert_raises(Handlers::ValidationError) do
      Handlers::Files.write(path: @test_dir, content: 'oops')
    end
  end

  # mkdir

  def test_mkdir_creates_directory
    dir_path = File.join(@test_dir, 'newdir')

    result = Handlers::Files.mkdir(path: dir_path)

    assert_kind_of Pathname, result
    assert File.directory?(dir_path)
  end

  def test_mkdir_raises_validation_error_if_exists
    assert_raises(Handlers::ValidationError) do
      Handlers::Files.mkdir(path: @test_dir)
    end
  end

  # delete

  def test_delete_removes_file
    file_path = File.join(@test_dir, 'del.txt')
    FileUtils.touch(file_path)

    result = Handlers::Files.delete(path: file_path)

    assert_equal true, result[:deleted]
    refute File.exist?(file_path)
  end

  def test_delete_removes_empty_directory
    dir_path = File.join(@test_dir, 'empty')
    FileUtils.mkdir(dir_path)

    result = Handlers::Files.delete(path: dir_path)

    assert_equal true, result[:deleted]
    refute File.exist?(dir_path)
  end

  def test_delete_raises_validation_error_for_nonempty_directory
    dir_path = File.join(@test_dir, 'nonempty')
    FileUtils.mkdir(dir_path)
    FileUtils.touch(File.join(dir_path, 'child.txt'))

    assert_raises(Handlers::ValidationError) do
      Handlers::Files.delete(path: dir_path)
    end
  end

  def test_delete_recursive_removes_nonempty_directory
    dir_path = File.join(@test_dir, 'recursive')
    FileUtils.mkdir(dir_path)
    FileUtils.touch(File.join(dir_path, 'child.txt'))

    result = Handlers::Files.delete(path: dir_path, recursive: true)

    assert_equal true, result[:deleted]
    refute File.exist?(dir_path)
  end

  def test_delete_raises_not_found
    assert_raises(Handlers::NotFoundError) do
      Handlers::Files.delete(path: File.join(@test_dir, 'gone'))
    end
  end

  # read with max_size

  def test_read_with_max_size_truncates
    file_path = File.join(@test_dir, 'large.txt')
    File.write(file_path, 'a' * 1000)

    result = Handlers::Files.read(path: file_path, max_size: 100)
    assert_equal 100, result.bytesize
  end

  def test_read_without_max_size_returns_full_content
    file_path = File.join(@test_dir, 'small.txt')
    File.write(file_path, 'hello')

    result = Handlers::Files.read(path: file_path)
    assert_equal 'hello', result
  end

  # A negative max_size used to reach File.read and raise an unrescued
  # ArgumentError, surfacing as a 500 instead of a 400.
  def test_read_with_negative_max_size_raises_validation_error
    file_path = File.join(@test_dir, 'neg.txt')
    File.write(file_path, 'hello')

    assert_raises(Handlers::ValidationError) do
      Handlers::Files.read(path: file_path, max_size: -5)
    end
  end

  def test_read_with_zero_max_size_raises_validation_error
    file_path = File.join(@test_dir, 'zero.txt')
    File.write(file_path, 'hello')

    assert_raises(Handlers::ValidationError) do
      Handlers::Files.read(path: file_path, max_size: 0)
    end
  end

  # write with append

  def test_write_append_adds_to_file
    file_path = File.join(@test_dir, 'append.txt')
    File.write(file_path, 'first')

    Handlers::Files.write(path: file_path, content: ' second', append: true)
    assert_equal 'first second', File.read(file_path)
  end

  def test_write_without_append_overwrites
    file_path = File.join(@test_dir, 'overwrite2.txt')
    File.write(file_path, 'old')

    Handlers::Files.write(path: file_path, content: 'new')
    assert_equal 'new', File.read(file_path)
  end

  # normalize_path — tilde expansion

  def test_normalize_path_expands_tilde
    result = Handlers::Files.normalize_path('~/foo')
    assert_equal File.join(Dir.home, 'foo'), result.to_s
  end

  # validate_path! — blocks forbidden paths

  def test_validate_path_blocks_etc_passwd
    path = Pathname.new('/etc/passwd')
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.validate_path!(path)
    end
  end

  def test_validate_path_allows_tmp
    path = Pathname.new(File.join(@test_dir, 'ok.txt'))
    # Should not raise
    Handlers::Files.validate_path!(path)
  end

  # --- sensitive-path deny-list ---
  #
  # These paths sit inside the user's own home and the user can edit them by
  # other means; the deny-list exists so an agent driving these tools on
  # injected input cannot establish access that outlives the session.

  # Exercises the path-based implementation used where PinnedDir is not
  # supported, whatever platform the suite runs on.
  def without_pinning
    Handlers::PinnedDir.stubs(:supported?).returns(false)
    Handlers::PinnedDir.stubs(:expected?).returns(false)
  end

  # A Linux host with /proc unmounted must not quietly use the weaker method.
  def test_file_operations_are_refused_on_linux_without_proc
    Handlers::PinnedDir.stubs(:supported?).returns(false)
    Handlers::PinnedDir.stubs(:expected?).returns(true)
    file = File.join(@test_dir, 'f.txt')
    File.write(file, 'x')

    assert_equal :unavailable, Handlers::Files.access_mode
    [-> { Handlers::Files.read(path: file) },
     -> { Handlers::Files.list(path: @test_dir) },
     -> { Handlers::Files.write(path: file, content: 'y') },
     -> { Handlers::Files.mkdir(path: File.join(@test_dir, 'd')) },
     -> { Handlers::Files.touch(path: file) },
     -> { Handlers::Files.delete(path: file) }].each do |operation|
      err = assert_raises(Handlers::NotSupportedError) { operation.call }
      assert_match(%r{/proc/self/fd}, err.message)
    end
    assert_equal 'x', File.read(file)
  end

  def test_access_mode_names_the_method_in_use
    Handlers::PinnedDir.stubs(:supported?).returns(true)
    assert_equal :pinned, Handlers::Files.access_mode

    without_pinning
    assert_equal :path_checked, Handlers::Files.access_mode
  end

  # A fake home under tmpdir, so tests never touch the real one.
  def with_fake_home
    fake = File.join(@test_dir, 'home')
    FileUtils.mkdir_p(fake)
    Dir.stub(:home, fake) { yield fake }
  end

  def assert_denied(rel)
    with_fake_home do |home|
      path = Handlers::Files.normalize_path(File.join(home, rel))
      assert_raises(Handlers::ForbiddenError, "expected #{rel} to be denied") do
        Handlers::Files.validate_path!(path)
      end
    end
  end

  def assert_allowed(rel)
    with_fake_home do |home|
      path = Handlers::Files.normalize_path(File.join(home, rel))
      Handlers::Files.validate_path!(path) # should not raise
    end
  end

  # The kernel's filesystems are refused whatever the allowed directories
  # are, even when a site names them as allowed.
  def test_system_directories_are_refused_even_when_allowed
    with_fake_home do |home|
      OodApi::SiteConfig.stubs(:allowlist_paths)
                        .returns(['/proc', '/sys', '/dev', home].map { |path| Pathname.new(path) })
      link = File.join(home, 'env-link')
      File.symlink('/proc/self/environ', link)
      stdin_link = File.join(home, 'stdin-link')
      File.symlink('/dev/stdin', stdin_link)

      ['/proc', '/proc/self/environ', '/proc/self/fd', '/sys', '/sys/kernel', '/dev', '/dev/null',
       '/proc/../proc/self/environ', '//proc/self/environ', '///dev/null'].each do |path|
        assert_raises(Handlers::ForbiddenError, path) { Handlers::Files.list(path: path) }
        assert_raises(Handlers::ForbiddenError, path) { Handlers::Files.read(path: path) }
      end
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: link) }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: stdin_link) }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.find(path: '/proc', name: 'environ') }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: '/dev/mqueue/x', content: 'x') }

      # Only those directories: a name that merely starts the same way is not one.
      ['/device-data/x', '/system/x', '/devel', '/proc-data', '/sysadmin/x', '/dev/shm', '/dev/shm/x',
       '//dev//shm/x'].each do |path|
        Handlers::Files.deny_system_directories!(Pathname.new(path))
      end
    end
  end

  # Through /proc/<pid>/root a file's kernel path has no /proc in it, so
  # each symlink hop's own spelling is checked.
  def test_a_link_through_another_processes_root_is_refused
    skip 'needs /proc' unless File.directory?('/proc/self/root')

    with_fake_home do |home|
      File.write(File.join(home, 'f'), 'secret')
      link = File.join(home, 'leaf')
      File.symlink("/proc/self/root#{File.realpath(home)}/f", link)

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: link) }
    end
  end

  # A user's own link into /proc or /dev, such as a history file pointed at
  # /dev/null, can still be removed: removing it never touches the target.
  def test_a_link_into_a_system_directory_can_be_removed
    with_fake_home do |home|
      link = File.join(home, 'history-link')
      File.symlink(File.directory?('/proc/self') ? '/proc/self/environ' : File::NULL, link)

      Handlers::Files.delete(path: link)

      refute File.symlink?(link)
    end
  end

  # /dev/shm is a temp directory, served like /tmp where the site allows it.
  def test_dev_shm_is_left_to_the_allowed_directories
    skip 'needs /dev/shm' unless File.directory?('/dev/shm') && File.writable?('/dev/shm')

    with_fake_home do |home|
      OodApi::SiteConfig.stubs(:allowlist_paths).returns([Pathname.new('/dev/shm'), Pathname.new(home)])
      own = File.join('/dev/shm', "ood-api-test-#{Process.pid}")
      Dir.mkdir(own, 0o700)
      path = File.join(own, 'f')
      Handlers::Files.write(path: path, content: 'x')

      assert_equal 'x', Handlers::Files.read(path: path)
    ensure
      FileUtils.rm_rf(own) if own
    end
  end

  # Wherever the kernel's filesystems are mounted, they are known by the
  # device they are on.
  def test_system_filesystems_are_refused_wherever_they_are_mounted
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, 'mnt'))
      File.write(File.join(home, 'mnt', 'environ'), 'TOKEN=x')
      stat = File.stat(File.join(home, 'mnt'))
      Handlers::Files.stubs(:system_devices).returns([[stat.dev_major, stat.dev_minor]])

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: File.join(home, 'mnt', 'environ')) }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.list(path: File.join(home, 'mnt')) }
    end
  end

  def test_system_devices_come_from_the_mount_table
    mountinfo = <<~MOUNTS
      22 1 259:2 / / rw,relatime shared:1 - ext4 /dev/root rw
      23 22 0:22 / /proc rw,nosuid shared:12 - proc proc rw
      24 22 0:23 / /sys rw,nosuid shared:7 - sysfs sysfs rw
      25 22 0:5 / /dev rw,nosuid shared:2 - devtmpfs devtmpfs rw,size=4k
      26 25 0:24 / /dev/shm rw,nosuid shared:3 - tmpfs tmpfs rw
      40 22 0:22 / /mnt/p rw,nosuid shared:12 - proc proc rw
      41 22 0:48 / /scratch rw,relatime - nfs4 server:/scratch rw
    MOUNTS

    assert_equal [[0, 22], [0, 23], [0, 5]], Handlers::Files.system_devices_in(mountinfo)
  end

  def test_denies_ssh_directory_and_contents
    assert_denied('.ssh')
    assert_denied('.ssh/authorized_keys')
    assert_denied('.ssh/id_rsa')
  end

  def test_denies_api_token_store
    assert_denied('.config/ondemand/tokens.json')
  end

  def test_denies_the_assistants_conversation_store
    assert_denied('ondemand/data/sys/ood-agent')
    assert_denied('ondemand/data/sys/ood-agent/ondemand.example.edu/conversations.json')
    assert_allowed('ondemand/data/sys/ood-agent-notes/x')
    assert_allowed('ondemand/data/sys/myapp/x')
  end

  # The lists are built when the file is loaded, so a fresh process with
  # OOD_PORTAL set is what shows the portal's store is on them.
  def test_a_sites_portal_puts_its_store_on_the_list
    root = File.expand_path('../..', __dir__)
    script = "require './app/handlers/files'; puts Handlers::Files::DENIED_DIRS.grep(/ood-agent/)"
    out, err, status = Open3.capture3({ 'OOD_PORTAL' => 'campus' }, RbConfig.ruby, '-rbundler/setup', '-e', script,
                                      chdir: root)

    assert status.success?, err
    assert_equal ['ondemand/data/sys/ood-agent', 'campus/data/sys/ood-agent'], out.split("\n")
  end

  def test_deleting_a_folder_above_the_store_leaves_it_alone
    with_fake_home do |home|
      store = File.join(home, 'ondemand', 'data', 'sys', 'ood-agent', 'host')
      FileUtils.mkdir_p(store)
      File.write(File.join(store, 'conversation.json'), '{}')

      [File.join(home, 'ondemand', 'data'), File.join(home, 'ondemand')].each do |above|
        assert_raises(Handlers::ForbiddenError) { Handlers::Files.delete(path: above, recursive: true) }
      end
      assert File.exist?(File.join(store, 'conversation.json'))
    end
  end

  def test_the_store_is_refused_where_a_linked_portal_folder_really_is
    with_fake_home do |home|
      real = File.join(home, 'stash')
      store = File.join(real, 'data', 'sys', 'ood-agent', 'host')
      FileUtils.mkdir_p(store)
      File.write(File.join(store, 'conversation.json'), '{}')
      File.symlink(real, File.join(home, 'ondemand'))

      [File.join(home, 'ondemand', 'data', 'sys', 'ood-agent', 'host', 'conversation.json'),
       File.join(store, 'conversation.json')].each do |path|
        assert_raises(Handlers::ForbiddenError, path) { Handlers::Files.read(path: path) }
      end
    end
  end

  def test_only_a_plain_portal_name_counts
    assert_equal ['ondemand'], Handlers::Files.portal_names(nil)
    assert_equal ['ondemand', 'hpc-portal'], Handlers::Files.portal_names('hpc-portal')
    ['', ' ', '..', 'a/b', '/abs', '.hidden'].each do |value|
      assert_equal ['ondemand'], Handlers::Files.portal_names(value), value.inspect
    end
  end

  def test_the_conversation_store_is_refused_to_every_file_tool
    with_fake_home do |home|
      store = File.join(home, 'ondemand', 'data', 'sys', 'ood-agent', 'host')
      FileUtils.mkdir_p(store)
      file = File.join(store, 'conversation.json')
      File.write(file, '{}')

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: file) }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.list(path: store) }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: file, content: 'x') }
      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.write(path: File.join(store, 'new.json'), content: 'x')
      end
      found = Handlers::Files.find(path: home, name: '*.json')
      refute_includes found[:matches].map(&:to_s), file
      assert_equal '{}', File.read(file)
    end
  end

  def test_denies_shell_init_files
    assert_denied('.bashrc')
    assert_denied('.zshrc')
    assert_denied('.profile')
  end

  def test_denies_systemd_user_units
    assert_denied('.config/systemd/user/evil.service')
  end

  def test_allows_ordinary_paths_that_merely_resemble_denied_ones
    assert_allowed('Documents/notes.txt')
    assert_allowed('.bashrc_backup')
    assert_allowed('sshkeys/mine.pub')
    assert_allowed('.config/other/app.json')
  end

  def test_denies_symlink_pointing_into_denied_directory
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, '.ssh'))
      link = File.join(home, 'sneaky')
      File.symlink(File.join(home, '.ssh'), link)

      path = Handlers::Files.normalize_path(File.join(link, 'authorized_keys'))
      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.validate_path!(path)
      end
    end
  end

  # A symlink whose target does not exist yet bypassed every layer. `exist?`
  # follows the link, so a dangling one looked missing: validate_path! ascended
  # the LINK's path instead of the target's, so a link in /tmp pointing at
  # ~/.bashrc resolved to /tmp, passed the allowed-roots check, and reached the
  # deny-list as a pair of paths neither of which was under $HOME. The write
  # then followed the link and created the file at the target.
  #
  # Absent files are the ones worth planting: .bashrc and .zshrc are missing on
  # plenty of HPC accounts, and ~/.ssh/authorized_keys on any account that has
  # never used key auth.
  def test_denies_dangling_symlink_pointing_at_a_denied_file
    with_fake_home do |home|
      ['.bashrc', '.zshrc', File.join('.ssh', 'authorized_keys')].each do |rel|
        target = File.join(home, rel)
        link = File.join(Dir.tmpdir, "dangling_#{Process.pid}_#{rel.tr('./', '_')}")
        FileUtils.rm_f([target, link])
        File.symlink(target, link)

        refute File.exist?(target), "#{rel} must not exist for this to be the dangling case"
        assert_raises(Handlers::ForbiddenError, "a dangling link to #{rel} must be refused") do
          Handlers::Files.validate_path!(Handlers::Files.normalize_path(link))
        end
      ensure
        FileUtils.rm_f(link)
      end
    end
  end

  # The link target is resolved lexically against the link's own directory, so
  # a relative target has to be handled too.
  def test_denies_dangling_symlink_with_a_relative_target
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, 'sub'))
      link = File.join(home, 'sub', 'rel_link')
      File.symlink('../.bashrc', link)

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(link))
      end
    end
  end

  # The guard must not refuse ordinary dangling links. Writing through a link
  # to a file that does not exist yet is normal, and the allowed roots are
  # realpath'd — so the target has to be resolved the same way or every
  # legitimate link in Dir.tmpdir is refused (on macOS /var vs /private/var).
  def test_allows_dangling_symlink_pointing_at_an_allowed_path
    with_fake_home do |home|
      [File.join(home, 'notes.txt'), File.join(Dir.tmpdir, "ok_#{Process.pid}.txt")].each do |target|
        link = "#{target}.link"
        FileUtils.rm_f([target, link])
        File.symlink(target, link)

        Handlers::Files.validate_path!(Handlers::Files.normalize_path(link))
      ensure
        FileUtils.rm_f([target, link])
      end
    end
  end

  # The dangling-leaf guard above does not cover a symlink ABOVE the target.
  # find_real_parent stops at the nearest existing ancestor, so a link like
  # /tmp/hd -> $HOME turns a request for /tmp/hd/.ssh/authorized_keys (leaf and
  # .ssh both absent) into the resolved path $HOME, whose path relative to home
  # is "" and matches no denied entry. The leaf is not itself a symlink, so the
  # dangling guard never fires, and the write landed on the real file.
  def test_denies_denied_path_reached_through_a_symlinked_ancestor
    with_fake_home do |home|
      link_dir = File.join(Dir.tmpdir, "anc_#{Process.pid}")
      FileUtils.rm_f(link_dir)
      File.symlink(home, link_dir)

      ['.bashrc', File.join('.ssh', 'authorized_keys'),
       File.join('.config', 'ondemand', 'tokens.json')].each do |rel|
        target = File.join(home, rel)
        FileUtils.rm_rf(File.dirname(target)) unless File.dirname(target) == home

        assert_raises(Handlers::ForbiddenError, "~/#{rel} must be refused through a symlinked ancestor") do
          Handlers::Files.validate_path!(Handlers::Files.normalize_path(File.join(link_dir, rel)))
        end
      end
    ensure
      FileUtils.rm_f(link_dir)
    end
  end

  # Symlinked ancestors are ordinary in home directories (~/scratch -> /scratch,
  # or a link back to home). Resolving through one must not refuse a legitimate
  # write, including one that creates intermediate directories.
  def test_allows_ordinary_paths_reached_through_a_symlinked_ancestor
    with_fake_home do |home|
      link_dir = File.join(Dir.tmpdir, "anc_ok_#{Process.pid}")
      FileUtils.rm_f(link_dir)
      File.symlink(home, link_dir)

      ['notes.txt', File.join('proj', 'deep', 'f.txt')].each do |rel|
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(File.join(link_dir, rel)))
      end
    ensure
      FileUtils.rm_f(link_dir)
    end
  end

  # macOS and Windows filesystems are usually case-insensitive, so
  # ~/.SSH/authorized_keys IS ~/.ssh/authorized_keys there. The deny-list
  # compared exact case, so the uppercase spelling was permitted and the write
  # landed on the canonical denied file. realpath canonicalises the case once
  # the path exists, so this only bit when the target did not yet exist — the
  # same window the two symlink bypasses used.
  def test_denies_denied_paths_spelled_in_a_different_case
    with_fake_home do |home|
      ['.BASHRC', '.Bashrc', File.join('.SSH', 'authorized_keys'),
       File.join('.Ssh', 'AUTHORIZED_KEYS'),
       File.join('.CONFIG', 'systemd', 'user', 'x.service')].each do |rel|
        target = File.join(home, rel)
        FileUtils.rm_rf(File.dirname(target)) unless File.dirname(target) == home

        assert_raises(Handlers::ForbiddenError, "#{rel} must be refused whatever its case") do
          Handlers::Files.validate_path!(Handlers::Files.normalize_path(target))
        end
      end
    end
  end

  # Case-folding must not widen the match: a name that merely starts with a
  # denied one is still ordinary.
  def test_case_folding_does_not_refuse_ordinary_paths
    with_fake_home do |home|
      ['.bashrc_backup', '.BASHRC_BACKUP', 'notes.txt', 'Documents/README',
       'sshkeys/mine.pub', '.configuration'].each do |rel|
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(File.join(home, rel)))
      end
    end
  end

  # The deny-list's stated purpose is stopping an agent on injected input from
  # establishing access that outlives the session. These all do exactly that
  # and were reachable: .bash_aliases is sourced by the stock Debian/Ubuntu
  # .bashrc, so denying .bashrc and allowing this protects the door and leaves
  # the window open; ~/.local/bin precedes the system paths in PATH by default
  # on current Fedora and Ubuntu, so a file there shadows a real command.
  def test_denies_other_session_outliving_write_targets
    with_fake_home do |home|
      ['.bash_aliases', '.gitconfig', '.netrc', '.forward', '.pam_environment',
       File.join('.local', 'bin', 'ls'),
       File.join('.config', 'git', 'config'),
       File.join('.config', 'autostart', 'x.desktop')].each do |rel|
        assert_raises(Handlers::ForbiddenError, "~/#{rel} must not be writable through this API") do
          Handlers::Files.validate_path!(Handlers::Files.normalize_path(File.join(home, rel)))
        end
      end
    end
  end

  # Widening the list must not catch neighbours. .inputrc is deliberately
  # absent: a user may reasonably manage it, and it is not a code-execution
  # path the way a git pager, a PATH shadow or a vimrc (which can run any
  # command when vim starts) is.
  def test_deny_list_widening_does_not_catch_neighbours
    with_fake_home do |home|
      ['.vimrc_notes', '.inputrc', '.bashrc_backup', '.gitconfig_backup', '.localrc',
       File.join('.local', 'share', 'x'),
       File.join('.config', 'other', 'app.json')].each do |rel|
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(File.join(home, rel)))
      end
    end
  end

  # APFS is normalization-insensitive: a name written in NFD reaches the same
  # file as its NFC spelling. The deny-list compares byte-exactly after
  # case-folding, so a non-ASCII entry would be bypassable the same way the
  # uppercase spellings were. Every entry is ASCII today, where NFD and NFC are
  # identical — this fails if that stops being true, so whoever adds such an
  # entry has to normalize the comparison rather than discover it in review.
  def test_deny_list_entries_stay_ascii_so_normalization_cannot_bypass_them
    offenders = (Handlers::Files::DENIED_EXACT + Handlers::Files::DENIED_DIRS).reject(&:ascii_only?)

    assert_empty offenders,
                 'non-ASCII deny entries need unicode_normalize on both sides of the comparison ' \
                 "(APFS treats NFD and NFC as the same file): #{offenders.inspect}"
  end

  # A single readlink follows one hop. With a -> b -> denied and the final
  # target absent, the check saw `b` — an innocuous name — and never examined
  # the real destination. One hop was refused; two were not. This escaped the
  # allowed roots as well as the deny-list, since neither check ever saw where
  # the write would land.
  def test_denies_multi_hop_symlink_chain_to_a_denied_file
    with_fake_home do |home|
      target = File.join(home, '.ssh', 'authorized_keys')
      FileUtils.mkdir_p(File.dirname(target))
      hops = (1..3).map { |i| File.join(home, "hop#{i}") }
      FileUtils.rm_f(hops)

      File.symlink(target, hops[0])
      File.symlink(hops[0], hops[1])
      File.symlink(hops[1], hops[2])

      hops.each_with_index do |link, i|
        assert_raises(Handlers::ForbiddenError, "a #{i + 1}-hop chain to authorized_keys must be refused") do
          Handlers::Files.validate_path!(Handlers::Files.normalize_path(link))
        end
      end
    ensure
      FileUtils.rm_f(hops || [])
    end
  end

  # A chain whose end is outside every allowed root must be refused too — that
  # is confinement, not just the deny-list.
  def test_denies_symlink_chain_leaving_the_allowed_roots
    with_fake_home do |home|
      outside = File.join(__dir__, '..', '..', 'tmp', "chain_escape_#{Process.pid}")
      links = [File.join(home, 'e1'), File.join(home, 'e2')]
      FileUtils.rm_f(links)
      File.symlink(outside, links[0])
      File.symlink(links[0], links[1])

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(links[1]))
      end
    ensure
      FileUtils.rm_f((links || []) + [outside].compact)
    end
  end

  # A chain that loops must be refused rather than followed forever.
  def test_refuses_a_symlink_loop_without_hanging
    with_fake_home do |home|
      a = File.join(home, 'loop_a')
      b = File.join(home, 'loop_b')
      FileUtils.rm_f([a, b])
      File.symlink(b, a)
      File.symlink(a, b)

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(a))
      end
    ensure
      FileUtils.rm_f([a, b].compact)
    end
  end

  # Chains to permitted destinations stay usable.
  def test_allows_multi_hop_symlink_chain_to_an_allowed_path
    with_fake_home do |home|
      target = File.join(home, 'ok.txt')
      links = [File.join(home, 'g1'), File.join(home, 'g2')]
      FileUtils.rm_f(links + [target])
      File.symlink(target, links[0])
      File.symlink(links[0], links[1])

      Handlers::Files.validate_path!(Handlers::Files.normalize_path(links[1]))
    ensure
      FileUtils.rm_f((links || []) + [target].compact)
    end
  end

  # A hardlink is a second name for the same inode. realpath resolves it to
  # itself, so name-based checks cannot see the denied original — the deny-list
  # has to compare device+inode.
  def test_denies_hardlink_to_a_denied_file
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, '.ssh'))
      original = File.join(home, '.ssh', 'id_rsa')
      File.write(original, 'PRIVATE KEY')
      alias_path = File.join(home, 'innocent_name')
      File.link(original, alias_path)

      path = Handlers::Files.normalize_path(alias_path)
      error = assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.validate_path!(path)
      end
      assert_match(%r{\.ssh/id_rsa}, error.message, 'should name the real denied path')
    end
  end

  # Startup code is refused to writes through a hardlink too, and stays
  # readable through one.
  def test_denies_writes_through_a_hardlink_to_an_ipython_startup_file
    with_fake_home do |home|
      startup = File.join(home, '.ipython', 'profile_default', 'startup')
      FileUtils.mkdir_p(startup)
      original = File.join(startup, '00-boot.py')
      File.write(original, 'print(1)')
      alias_path = File.join(home, 'notes', 'boot.py')
      FileUtils.mkdir_p(File.dirname(alias_path))
      File.link(original, alias_path)
      path = Handlers::Files.normalize_path(alias_path)

      error = assert_raises(Handlers::ForbiddenError) { Handlers::Files.validate_path!(path) }
      assert_match(/00-boot\.py/, error.message)
      Handlers::Files.reading { Handlers::Files.validate_path!(path) }
    end
  end

  def test_denies_hardlink_to_a_denied_shell_init_file
    with_fake_home do |home|
      original = File.join(home, '.bashrc')
      File.write(original, 'export PATH=/usr/bin')
      alias_path = File.join(home, 'notes.txt')
      File.link(original, alias_path)

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(alias_path))
      end
    end
  end

  def test_allows_a_hardlink_between_two_ordinary_files
    with_fake_home do |home|
      original = File.join(home, 'data.txt')
      File.write(original, 'ordinary')
      alias_path = File.join(home, 'data_link.txt')
      File.link(original, alias_path)

      Handlers::Files.validate_path!(Handlers::Files.normalize_path(alias_path)) # no raise
    end
  end

  # validate_path! only inspects the target. Recursion would sweep denied paths
  # beneath an allowed parent — deleting ~/.config takes the token store with it.
  def test_recursive_delete_refuses_to_sweep_a_denied_subdirectory
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, '.config', 'ondemand'))
      File.write(File.join(home, '.config', 'ondemand', 'tokens.json'), '[]')

      error = assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.delete(path: File.join(home, '.config'), recursive: true)
      end
      assert_match(%r{\.config/ondemand}, error.message)
      assert File.exist?(File.join(home, '.config', 'ondemand', 'tokens.json')),
             'token store must survive the refused delete'
    end
  end

  def test_recursive_delete_of_an_ordinary_tree_still_works
    with_fake_home do |home|
      tree = File.join(home, 'scratch', 'nested')
      FileUtils.mkdir_p(tree)
      File.write(File.join(tree, 'f.txt'), 'x')

      Handlers::Files.delete(path: File.join(home, 'scratch'), recursive: true)
      refute File.exist?(File.join(home, 'scratch'))
    end
  end

  # A full disk or exhausted quota is a 507, not a 500. Only `write` mapped
  # these; touch and mkdir let the raw Errno escape as an unexplained 500.
  # EDQUOT matters more than ENOSPC in practice — per-user home quotas are
  # routine on HPC sites.
  def test_touch_maps_out_of_space_to_storage_error
    with_fake_home do |home|
      target = File.join(home, 'f.txt')
      without_pinning
      FileUtils.stubs(:touch).raises(Errno::ENOSPC)
      assert_raises(Handlers::StorageError) { Handlers::Files.touch(path: target) }
    end
  end

  def test_mkdir_maps_out_of_space_to_storage_error
    with_fake_home do |home|
      without_pinning
      FileUtils.stubs(:mkdir_p).raises(Errno::ENOSPC)
      assert_raises(Handlers::StorageError) { Handlers::Files.mkdir(path: File.join(home, 'd')) }
    end
  end

  def test_quota_exceeded_is_reported_distinctly
    with_fake_home do |home|
      without_pinning
      FileUtils.stubs(:touch).raises(Errno::EDQUOT)
      err = assert_raises(Handlers::StorageError) { Handlers::Files.touch(path: File.join(home, 'f.txt')) }
      assert_match(/quota/i, err.message)
    end
  end

  # Reading a FIFO blocks in read(2) until someone writes, wedging the
  # Passenger worker; with passenger_min_instances 0 that takes the app down
  # for that user. Device nodes are worse — /dev/zero never ends.
  def test_read_refuses_a_fifo_instead_of_blocking
    with_fake_home do |home|
      fifo = File.join(home, 'pipe')
      begin
        File.mkfifo(fifo)
      rescue NotImplementedError, Errno::EPERM
        skip 'mkfifo unavailable'
      end

      err = assert_raises(Handlers::ValidationError) { Handlers::Files.read(path: fifo) }
      assert_match(/regular file/i, err.message)
    end
  end

  def test_read_still_accepts_an_ordinary_file
    with_fake_home do |home|
      f = File.join(home, 'ok.txt')
      File.write(f, 'hello')
      assert_equal 'hello', Handlers::Files.read(path: f)
    end
  end

  # ENOTDIR/ELOOP/ENAMETOOLONG are the caller's mistake, not a server fault.
  # They escaped as blank 500s on REST and -32603 on MCP.
  def test_write_under_a_non_directory_is_a_validation_error
    with_fake_home do |home|
      plain = File.join(home, 'plain.txt')
      File.write(plain, 'x')

      assert_raises(Handlers::ValidationError) do
        Handlers::Files.write(path: File.join(plain, 'child.txt'), content: 'x')
      end
    end
  end

  def test_overlong_name_is_a_validation_error
    with_fake_home do |home|
      assert_raises(Handlers::ValidationError) do
        Handlers::Files.write(path: File.join(home, 'a' * 300), content: 'x')
      end
    end
  end

  # The encoding guard protects the security check itself. Pathname#ascend
  # matches against a regex and raises ArgumentError on invalid UTF-8, and
  # validate_path! reaches it via find_real_parent — so one stray byte crashed
  # out of the allowed-roots and deny-list checks before they reached a
  # verdict, surfacing as a 500 instead of a refusal.
  def test_invalid_utf8_path_is_rejected_before_the_deny_list_runs
    bad = (+'/tmp/x').force_encoding('UTF-8') << 255.chr('BINARY').force_encoding('UTF-8')

    err = assert_raises(Handlers::ValidationError) { Handlers::Files.list(path: bad) }
    assert_match(/UTF-8/, err.message)
  end

  def test_null_byte_path_is_rejected
    err = assert_raises(Handlers::ValidationError) { Handlers::Files.list(path: "/tmp/x\0.txt") }
    assert_match(/null byte/, err.message)
  end

  # A symlink loop makes `exist?` false — the kernel answers ELOOP rather than
  # "no" — so `mkpath` ran on a parent that was already there and raised
  # EEXIST, which write did not rescue. mkdir rescued it; its siblings did not.
  def test_write_through_a_symlink_loop_is_a_client_error
    loop_a = File.join(@test_dir, 'loop_a')
    loop_b = File.join(@test_dir, 'loop_b')
    File.symlink(loop_b, loop_a)
    File.symlink(loop_a, loop_b)

    error = assert_raises(Handlers::ValidationError, Handlers::ForbiddenError) do
      Handlers::Files.write(path: File.join(loop_a, 'child.txt'), content: 'x')
    end
    refute_nil error
  ensure
    FileUtils.rm_f([loop_a, loop_b])
  end

  # max_size was guarded with `to_i < 1`, and to_i on Float::INFINITY raises
  # FloatDomainError rather than returning a number. The REST route's
  # /\A\d+\z/ blocked that spelling, so MCP — which passes the value straight
  # through — was the only way in, and it produced a JSON-RPC internal error.
  def test_max_size_rejects_values_that_are_not_finite_integers
    path = File.join(@test_dir, 'readable.txt')
    File.write(path, 'content')

    # An oversized JSON literal arrives as Float::INFINITY, which is the shape
    # an MCP client actually sends.
    from_json = JSON.parse('{"max_size":1e400}')['max_size']
    assert_equal Float::INFINITY, from_json

    [from_json, Float::INFINITY, -Float::INFINITY, Float::NAN, 'abc', {}, [], 0, -1].each do |value|
      assert_raises(Handlers::ValidationError, "max_size #{value.inspect} must be a 400") do
        Handlers::Files.read(path: path, max_size: value)
      end
    end

    assert_equal 'con', Handlers::Files.read(path: path, max_size: 3)
    assert_equal 'content', Handlers::Files.read(path: path)
  end

  # write had no type check at all: a PUT to a FIFO blocked the worker for good.
  def test_write_refuses_a_fifo_instead_of_blocking
    fifo = File.join(@test_dir, 'pipe')
    begin
      File.mkfifo(fifo)
    rescue NotImplementedError, Errno::EPERM
      skip 'mkfifo unavailable'
    end

    Timeout.timeout(5) do
      err = assert_raises(Handlers::ValidationError) { Handlers::Files.write(path: fifo, content: 'x') }
      assert_match(/regular file/i, err.message)
    end
  end

  # The path is validated as a string and then opened, which resolves it again.
  # Simulates another user swapping the leaf for a symlink between the two: the
  # destination recorded at validation no longer matches what the open reached.
  def test_write_refuses_and_does_not_truncate_when_the_path_is_swapped_after_validation
    victim = File.join(@test_dir, 'victim.txt')
    File.write(victim, 'keep')
    shared = File.join(@test_dir, 'shared')
    FileUtils.mkdir_p(shared)
    out = File.join(shared, 'out')
    validated_as = Pathname.new(shared).realpath.join('out')
    File.symlink(victim, out)
    without_pinning
    Handlers::PathCheckedFiles.stubs(:expected_destination).returns(validated_as)

    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: out, content: 'overwritten') }
    assert_equal 'keep', File.read(victim)
  end

  def test_read_refuses_when_the_path_is_swapped_after_validation
    secret = File.join(@test_dir, 'secret.txt')
    File.write(secret, 'secret')
    out = File.join(@test_dir, 'out')
    validated_as = Pathname.new(@test_dir).realpath.join('out')
    File.symlink(secret, out)
    without_pinning
    Handlers::PathCheckedFiles.stubs(:expected_destination).returns(validated_as)

    assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: out) }
  end

  def test_write_through_a_symlink_to_an_allowed_file_still_works
    target = File.join(@test_dir, 'target.txt')
    File.write(target, 'old')
    link = File.join(@test_dir, 'link')
    File.symlink(target, link)

    Handlers::Files.write(path: link, content: 'new')

    assert_equal 'new', File.read(target)
    assert File.symlink?(link)
  end

  def test_append_and_overwrite_semantics_are_unchanged
    f = File.join(@test_dir, 'log.txt')
    Handlers::Files.write(path: f, content: 'a much longer first line')
    Handlers::Files.write(path: f, content: 'short')
    assert_equal 'short', File.read(f)

    Handlers::Files.write(path: f, content: '+more', append: true)
    assert_equal 'short+more', File.read(f)
  end

  def test_unknown_tilde_user_is_a_client_error
    assert_raises(Handlers::ValidationError) { Handlers::Files.list(path: '~no_such_user_xyz/x') }
  end

  # `directory?` follows links, so this used to reach rmdir and raise ENOTDIR.
  def test_delete_removes_a_symlink_to_a_directory_without_touching_the_directory
    dir = File.join(@test_dir, 'real')
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'keep.txt'), 'keep')
    link = File.join(@test_dir, 'link')
    File.symlink(dir, link)

    Handlers::Files.delete(path: link)

    refute File.symlink?(link)
    assert_equal 'keep', File.read(File.join(dir, 'keep.txt'))
  end

  # Unlinking never follows the link, so a target outside the allowed roots
  # does not stop the link itself from being removed.
  def test_delete_removes_a_symlink_whose_target_is_outside_the_allowed_roots
    ['/nonexistent/x', '/etc/passwd'].each do |target|
      link = File.join(@test_dir, 'outside')
      File.symlink(target, link)

      Handlers::Files.delete(path: link)

      refute File.symlink?(link)
    end
    assert File.exist?('/etc/passwd')
  end

  def test_delete_still_refuses_a_symlink_at_a_denied_location
    with_fake_home do |home|
      link = File.join(home, '.bashrc')
      File.symlink(File.join(home, 'elsewhere'), link)

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.delete(path: link) }
      assert File.symlink?(link)
    end
  end

  def test_delete_removes_a_dangling_symlink
    link = File.join(@test_dir, 'dangling')
    File.symlink(File.join(@test_dir, 'gone'), link)

    Handlers::Files.delete(path: link)

    refute File.symlink?(link)
  end

  # --- site allowlist ---

  def with_site_allowlist(*paths)
    ENV['OOD_ALLOWLIST_PATH'] = paths.join(':')
    yield
  ensure
    ENV.delete('OOD_ALLOWLIST_PATH')
  end

  # A site that restricts the Dashboard file browser gets the same limits here.
  def test_site_allowlist_replaces_the_default_roots
    scratch = File.join(@test_dir, 'scratch')
    other = File.join(@test_dir, 'other')
    FileUtils.mkdir_p([scratch, other])
    File.write(File.join(other, 'f.txt'), 'x')

    with_site_allowlist(scratch) do
      Handlers::Files.write(path: File.join(scratch, 'ok.txt'), content: 'ok')
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.read(path: File.join(other, 'f.txt')) }
    end
  end

  def test_site_allowlist_can_exclude_home_and_tmp
    scratch = File.join(@test_dir, 'scratch')
    FileUtils.mkdir_p(scratch)

    with_site_allowlist(scratch) do
      with_fake_home do |home|
        assert_raises(Handlers::ForbiddenError) { Handlers::Files.list(path: home) }
      end
      refute Handlers::Files.path_allowed?('/tmp')
    end
  end

  def test_denied_paths_stay_denied_under_a_site_allowlist
    with_fake_home do |home|
      with_site_allowlist(home) do
        path = Handlers::Files.normalize_path(File.join(home, '.ssh', 'authorized_keys'))
        assert_raises(Handlers::ForbiddenError) { Handlers::Files.validate_path!(path) }
      end
    end
  end

  # --- deny-list additions ---

  def test_login_and_startup_paths_found_writable_by_the_audit_are_denied
    ['bin/ls', '.bashrc.d/x.sh', '.k5login', '.rhosts', '.zlogout', '.config/environment.d/x.conf',
     '.config/fish/config.fish', '.vnc/xstartup', '.jupyter/jupyter_notebook_config.py',
     '.local/lib/python3.11/site-packages/usercustomize.py', '.Rprofile',
     'code/repo/.git/hooks/pre-commit', 'code/repo/.git/config', 'code/repo/.git/HEAD',
     'code/sub/.git'].each { |rel| assert_denied(rel) }
  end

  def test_credential_stores_are_denied
    ['.aws/credentials', '.kube/config', '.docker/config.json', '.git-credentials', '.pgpass',
     '.config/gh/hosts.yml', '.config/rclone/rclone.conf', '.gnupg/private-keys-v1.d/k'].each do |rel|
      assert_denied(rel)
    end
  end

  def test_ordinary_paths_near_the_denied_ones_are_still_allowed
    ['binaries/tool', 'code/repo/.gitignore', 'code/repo/.github/workflows/ci.yml',
     '.config/app/settings.json', 'notes/.aws-notes.txt', '.local/share/x', '.local/lib/other/x.py',
     'venvs/lab/lib/python3.11/site-packages/mypkg/__init__.py', 'notebooks/.ipynb_checkpoints/a.ipynb',
     '.cache/huggingface/hub/models--x/config.json', 'jupyter/kernel.json'].each { |rel| assert_allowed(rel) }
  end

  # Each of these runs as code the next time the user starts IPython, a
  # Jupyter kernel or server, or any Python process.
  def test_python_and_jupyter_startup_paths_are_denied
    ['.ipython/profile_default/ipython_config.py', '.ipython/profile_default/ipython_kernel_config.py',
     '.ipython/profile_lab/startup/00-x.py', '.local/share/jupyter/kernels/python3/kernel.json',
     '.local/share/jupyter/runtime/kernel-1.json', '.local/etc/jupyter/jupyter_server_config.py',
     '.local/lib/python3.11/site-packages/numpy/__init__.py',
     '.local/lib/python3.9/site-packages/mypkg.py', '.local/lib/python3.11/site-packages'].each do |rel|
      assert_denied(rel)
    end
  end

  def test_package_and_container_registry_credentials_are_denied
    ['.npmrc', '.pypirc', '.vault-token', '.cache/huggingface/token', '.cache/huggingface/stored_tokens',
     '.huggingface/token', '.apptainer/remote.yaml', '.apptainer/docker-config.json', '.apptainer/keys/pgp-secret',
     '.singularity/remote.yaml', '.singularity/sypgp/pgp-secret', '.config/containers/auth.json',
     '.config/pip/pip.conf', '.pip/pip.conf', '.local/share/jupyter/runtime/kernel-1.json',
     '.config/jupyter/jupyter_server_config.json'].each { |rel| assert_denied(rel) }
  end

  # Secrets are refused to reads as well as writes.
  def test_credentials_are_denied_to_reads_too
    ['.npmrc', '.cache/huggingface/token', '.apptainer/remote.yaml', '.condarc', '.config/uv/uv.toml',
     '.local/share/jupyter/runtime/kernel-1.json', '.local/share/jupyter/notebook_secret',
     '.ipython/profile_default/security/ipcontroller-client.json',
     '.ipython/profile_lab/security/ipcontroller-engine.json'].each do |rel|
      with_fake_home do |home|
        path = Handlers::Files.normalize_path(File.join(home, rel))
        assert_raises(Handlers::ForbiddenError, "~/#{rel} must not be readable") do
          Handlers::Files.reading { Handlers::Files.validate_path!(path) }
        end
      end
    end
  end

  def assert_read_denied(path)
    normalized = Handlers::Files.normalize_path(path)
    assert_raises(Handlers::ForbiddenError, "#{path} must not be readable") do
      Handlers::Files.reading { Handlers::Files.validate_path!(normalized) }
    end
  end

  def assert_read_allowed(path)
    Handlers::Files.reading { Handlers::Files.validate_path!(Handlers::Files.normalize_path(path)) }
  end

  # A Batch Connect session's connection.yml and *.passwd hold the password
  # that opens the running desktop or notebook; its output.log does not.
  def test_batch_connect_session_secrets_are_denied_to_reads
    with_fake_home do |home|
      default = File.join(home, 'ondemand/data/sys/dashboard')
      custom = File.join(home, 'custom-data')
      OodApi::SiteConfig.stubs(:dashboard_data_root).returns(Pathname.new(custom))
      [default, custom].each do |root|
        session = File.join(root, 'batch_connect/sys/bc_desktop/output/4f0c-11ef')
        FileUtils.mkdir_p(session)
        ['connection.yml', 'vnc.passwd', 'Connection.YML'].each { |name| assert_read_denied(File.join(session, name)) }
        assert_read_denied(File.join(root, 'batch_connect/usr/alice/jupyter/output/abc/connection.yml'))
        assert_read_allowed(File.join(session, 'output.log'))
        assert_read_allowed(File.join(root, 'batch_connect/sys/bc_desktop/connection.yml'))
      end
    end
  end

  # A data root the env file names in a way this app can't work out could be
  # anywhere, so the session and data-root rules then apply to any path
  # with a batch_connect directory in it.
  def test_with_an_unknown_data_root_any_batch_connect_directory_is_held_to_the_rules
    root = File.join(@test_dir, 'somewhere')
    session = File.join(root, 'batch_connect/sys/bc_desktop/output/abc')
    FileUtils.mkdir_p(session)
    secret = File.join(session, 'connection.yml')
    record = File.join(root, 'batch_connect/db/abc')

    assert_read_allowed(secret)
    assert_write_allowed(record)

    OodApi::SiteConfig.stubs(:dashboard_data_root_unresolved?).returns(true)
    assert_read_denied(secret)
    assert_denied_path(record)
    assert_denied_path(File.join(session, 'script.sh'))
    assert_read_allowed(File.join(session, 'output.log'))
    assert_write_allowed(File.join(root, 'notes/batch_connect.txt'))
  end

  # Kerberos and grid proxy credential caches live in /tmp by default, so
  # they are refused by name under every allowed root, not only home.
  def test_credential_caches_are_denied_under_every_allowed_root
    ['krb5cc_1000', 'krb5cc_1000_aBcD', 'KRB5CC_1000', 'x509up_u1000', 'tkt1000', 'tkt', 'tkt_1000',
     'krb5cc_1000.d/tkt'].each do |name|
      path = File.join(@test_dir, name)
      assert_read_denied(path)
      assert_raises(Handlers::ForbiddenError, "#{name} must not be written") do
        Handlers::Files.validate_path!(Handlers::Files.normalize_path(path))
      end
    end
    ['tktools.py', 'notes-krb5cc.txt', 'x509.pem', 'run/tickets.csv', 'proj/tkt2024/data.csv',
     'krb5cc_1000.d/notes.txt'].each do |name|
      assert_read_allowed(File.join(@test_dir, name))
    end
  end

  # tkt<n> is a ticket cache only in a temp directory; elsewhere it is an
  # ordinary name. krb5cc_ and x509up_u are refused anywhere.
  def test_tkt_names_are_refused_only_in_a_temp_directory
    Handlers::Files.stubs(:temp_root?).returns(false)
    assert_read_allowed(File.join(@test_dir, 'proj/tkt2024'))
    assert_read_denied(File.join(@test_dir, 'proj/krb5cc_1000'))
    assert_read_denied(File.join(@test_dir, 'proj/x509up_u1000'))
  end

  # Browser profiles, shell histories and the credential stores of data
  # transfer, cloud, package and assistant tools hold passwords and tokens.
  def test_more_credential_stores_are_denied_to_reads
    ['.mozilla/firefox/x.default/logins.json', '.config/google-chrome/Default/Cookies',
     '.config/chromium/Default/Login Data', '.config/BraveSoftware/Brave-Browser/Default/Cookies',
     '.bash_history', '.zsh_history', '.python_history', '.psql_history', '.mysql_history', '.lesshst',
     '.node_repl_history', '.irods/irods_environment.json', '.irods/.irodsA', '.globus/usercred.pem',
     '.globus-native-apps.cfg', '.s3cfg', '.boto', '.config/hub', '.kaggle/kaggle.json', '.cargo/credentials',
     '.cargo/credentials.toml', '.gem/credentials', '.m2/settings.xml', '.terraform.d/credentials.tfrc.json',
     '.mc/config.json', '.oci/config', '.claude/.credentials.json', '.codex/auth.json',
     '.local/share/keyrings/login.keyring', '.password-store/email.gpg'].each do |rel|
      with_fake_home { |home| assert_read_denied(File.join(home, rel)) }
    end
    ['.cargo/config.toml', '.gem/specs/x', '.m2/repository/x.jar', '.config/hubble.yml', 'history.txt',
     '.terraform.d/plugins/x'].each do |rel|
      with_fake_home { |home| assert_read_allowed(File.join(home, rel)) }
    end
  end

  def assert_write_denied_read_allowed(path)
    normalized = Handlers::Files.normalize_path(path)
    assert_raises(Handlers::ForbiddenError, "#{path} must not be writable") do
      Handlers::Files.validate_path!(normalized)
    end
    assert_read_allowed(path)
  end

  def assert_denied_path(path)
    assert_raises(Handlers::ForbiddenError, "#{path} must not be writable") do
      Handlers::Files.validate_path!(Handlers::Files.normalize_path(path))
    end
  end

  def assert_write_allowed(path)
    Handlers::Files.validate_path!(Handlers::Files.normalize_path(path))
  end

  # A conda install's activation scripts and the directories its init puts
  # on PATH run at every login.
  def test_conda_and_mamba_startup_paths_are_denied_to_writes
    with_fake_home do |home|
      ['miniconda3/etc/profile.d/conda.sh', 'anaconda3/bin/python', 'miniforge3/condabin/conda',
       'mambaforge/bin/mamba', 'micromamba/etc/profile.d/micromamba.sh'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      ['miniconda3/envs/lab/data.csv', 'miniconda3/pkgs/x.tar.bz2', 'projects/bin2/x'].each do |rel|
        assert_write_allowed(File.join(home, rel))
      end
    end
  end

  # conda's own code runs at every login through its init hook, and an
  # environment's activate.d scripts run whenever it is activated. Only the
  # environments and the package cache of a conda install can be written.
  def test_a_conda_install_is_denied_to_writes_apart_from_envs_and_pkgs
    with_fake_home do |home|
      ['miniconda3/lib/python3.11/site-packages/conda/cli/main.py', 'miniforge3/etc/fish/conf.d/conda.fish',
       'anaconda3/shell/condabin/conda-hook.ps1', 'micromamba/condarc',
       'miniconda3/envs/lab/etc/conda/activate.d/env.sh', '.conda/envs/x/etc/conda/deactivate.d/y.sh',
       'proj/env/etc/conda/activate.d/z.sh'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      ['miniconda3/envs/lab/lib/python3.11/site-packages/mypkg/x.py', 'miniconda3/pkgs/x.tar.bz2',
       '.conda/envs/x/data.csv', 'proj/etc/conda-notes.txt'].each { |rel| assert_write_allowed(File.join(home, rel)) }
    end
  end

  # conda links a package's files into each install that uses it, so a file
  # in pkgs or an env can be the same file as one in the base install.
  def test_a_file_a_conda_install_shares_with_another_is_not_changed
    with_fake_home do |home|
      pkg = File.join(home, 'miniconda3/pkgs/conda-24.1/lib/conda/main.py')
      env = File.join(home, 'miniconda3/envs/x/lib/conda/main.py')
      [pkg, env].each { |f| FileUtils.mkdir_p(File.dirname(f)) }
      File.write(pkg, 'original')
      File.link(pkg, env)

      [pkg, env].each do |path|
        error = assert_raises(Handlers::ForbiddenError, path) { Handlers::Files.write(path: path, content: 'x') }
        assert_match(/shared with other conda installs/, error.message)
        assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: path, content: 'x', append: true) }
      end
      assert_equal 'original', File.read(pkg)

      Handlers::Files.write(path: File.join(home, 'miniconda3/envs/x/new.txt'), content: 'new')
      single = File.join(home, 'miniconda3/envs/x/single.txt')
      File.write(single, 'a')
      Handlers::Files.write(path: single, content: 'b')
      plain = File.join(home, 'proj/a.txt')
      FileUtils.mkdir_p(File.dirname(plain))
      File.write(plain, 'a')
      File.link(plain, File.join(home, 'proj/b.txt'))
      Handlers::Files.write(path: plain, content: 'b')
    end
  end

  # Every conda prefix has a conda-meta directory, wherever it was made, and
  # its files are hardlinked from the same package cache as base's.
  def test_a_hardlinked_file_in_any_conda_prefix_is_not_changed
    with_fake_home do |home|
      base = File.join(@test_dir, 'cache/site.py')
      FileUtils.mkdir_p(File.dirname(base))
      File.write(base, 'original')
      env = File.join(home, 'proj/env')
      FileUtils.mkdir_p(File.join(env, 'conda-meta'))
      shared = File.join(env, 'lib/python3.11/site.py')
      FileUtils.mkdir_p(File.dirname(shared))
      File.link(base, shared)

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: shared, content: 'x') }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: shared, content: 'x', append: true) }
      assert_equal 'original', File.read(base)
      Handlers::Files.write(path: File.join(env, 'lib/python3.11/new.py'), content: 'x')

      plain = File.join(home, 'other/lib/python3.11/site.py')
      FileUtils.mkdir_p(File.dirname(plain))
      File.write(plain, 'a')
      File.link(plain, File.join(home, 'other/copy.py'))
      Handlers::Files.write(path: plain, content: 'b')
    end
  end

  # A base install under a name of its own is found by what it holds.
  def test_a_conda_base_under_any_name_is_denied_to_writes_apart_from_envs_and_pkgs
    with_fake_home do |home|
      base = File.join(home, 'my-conda')
      ['conda-meta', 'condabin', 'envs/lab', 'pkgs'].each { |d| FileUtils.mkdir_p(File.join(base, d)) }

      ['lib/python3.11/site-packages/conda/main.py', 'etc/profile.d/conda.sh', 'bin/python'].each do |rel|
        assert_write_denied_read_allowed(File.join(base, rel))
      end
      ['envs/lab/data.csv', 'pkgs/x.tar.bz2'].each { |rel| assert_write_allowed(File.join(base, rel)) }

      FileUtils.mkdir_p(File.join(home, 'proj/conda-meta'))
      assert_write_allowed(File.join(home, 'proj/lib/x.py'))
    end
  end

  # Conda is often moved off a small home quota and linked back.
  def test_a_linked_conda_install_is_denied_where_it_really_is
    with_fake_home do |home|
      real = File.join(@test_dir, 'scratch-conda')
      FileUtils.mkdir_p(File.join(real, 'lib'))
      FileUtils.mkdir_p(File.join(real, 'envs/lab'))
      File.symlink(real, File.join(home, 'miniconda3'))

      assert_denied_path(File.join(real, 'lib/python3.11/site-packages/conda/x.py'))
      assert_write_allowed(File.join(real, 'envs/lab/data.csv'))
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.delete(path: File.join(home, 'miniconda3/lib'), recursive: true) }
    end
  end

  # Python runs every .pth file in a site-packages it loads, in any
  # environment, and sitecustomize or usercustomize wherever it finds one.
  def test_python_startup_files_in_any_environment_are_denied_to_writes
    with_fake_home do |home|
      ['venvs/lab/lib/python3.11/site-packages/evil.pth', 'proj/.venv/lib/python3.12/site-packages/x.pth',
       'miniconda3/envs/lab/lib/python3.10/site-packages/a.pth', 'proj/sitecustomize.py',
       'proj/usercustomize.py', 'lib/sitecustomize/__init__.py'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      ['venvs/lab/lib/python3.11/site-packages/mypkg/__init__.py', 'proj/notes.pth.txt',
       'proj/customize.py'].each { |rel| assert_write_allowed(File.join(home, rel)) }
    end
  end

  # Editors, terminal tools and Node's version manager run these at start.
  def test_editor_and_shell_tool_startup_files_are_denied_to_writes
    with_fake_home do |home|
      ['.cargo/env', '.nvm/nvm.sh', '.vimrc', '.vim/plugin/x.vim', '.config/nvim/init.lua', '.emacs',
       '.emacs.d/init.el', '.tmux.conf', '.screenrc', '.hgrc', '.curlrc', '.wgetrc'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      ['.cargo/registry/x', '.vim_notes.txt'].each { |rel| assert_write_allowed(File.join(home, rel)) }
    end
  end

  # Module systems, Spack, conda, matplotlib and VS Code read these when
  # they start, and a task runs a command.
  def test_hpc_environment_and_tool_configs_are_denied_to_writes
    with_fake_home do |home|
      ['.modulerc', '.modulerc.lua', '.lmod.d/default', '.config/lmod/lmodrc.lua', '.spack/config.yaml',
       '.mambarc', '.config/matplotlib/matplotlibrc', '.config/code-server/config.yaml',
       '.local/share/code-server/User/settings.json', 'proj/.vscode/tasks.json'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      assert_denied_path(File.join(home, '.condarc'))
      ['proj/.vscode/settings.json', 'proj/.vscode/launch.json', 'proj/lab.code-workspace',
       'ondemand/share/myapp/form.yml'].each { |rel| assert_write_denied_read_allowed(File.join(home, rel)) }
      assert_write_allowed(File.join(home, 'proj/.vscode/notes.md'))
    end
    assert_denied_path(File.join(@test_dir, 'p/.vscode/tasks.json'))
  end

  # Sandbox apps run as the user from the Dashboard; a session's staged
  # files run when it starts; a launcher's form.yml says what a Project
  # Manager launch submits.
  def test_ondemand_apps_sessions_and_launchers_are_denied_to_writes
    with_fake_home do |home|
      session = 'ondemand/data/sys/dashboard/batch_connect/sys/bc_desktop/output/4f0c-11ef'
      ['ondemand/dev/myapp/form.yml', "#{session}/script.sh", "#{session}/before.sh", "#{session}/output.log",
       'projects/p/.ondemand/launchers/aaaa0001/form.yml'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      ['ondemand/devnotes/x', 'projects/p/.ondemand/launchers/aaaa0001/notes.txt',
       'ondemand/data/sys/dashboard/batch_connect/sys/bc_desktop/notes.txt'].each do |rel|
        assert_write_allowed(File.join(home, rel))
      end
    end
    assert_denied_path(File.join(@test_dir, 'shared/p/.ondemand/launchers/aaaa0001/form.yml'))
  end

  FakeStat = Struct.new(:uid, :world_writable, :sticky) do
    def world_writable? = world_writable
    def sticky? = sticky
  end

  # Whether a directory is safe to create or write an entry in. The cases
  # that need another user's directory are worked through here, since a
  # test can't make one.
  def test_which_directories_are_safe_to_write_in
    me = Process.euid
    other = me + 1
    refuse = lambda do |stat, creating_directory: false, temp: true|
      Handlers::Files.unsafe_directory_reason(stat, creating_directory: creating_directory, temp: temp)
    end

    assert_nil refuse.call(FakeStat.new(me, false, false))
    assert_match(/writable by everyone/, refuse.call(FakeStat.new(me, 0o777, false)))
    assert_match(/writable by everyone/, refuse.call(FakeStat.new(other, 0o777, false), temp: false))
    # /tmp: a new directory of the user's own may be made in it, a file may not.
    assert_match(/directory of the user's own/, refuse.call(FakeStat.new(0, 0o777, true)))
    assert_nil refuse.call(FakeStat.new(0, 0o777, true), creating_directory: true)
    assert_nil refuse.call(FakeStat.new(me, 0o777, true))
    # Another user's directory in a temp root; outside one, shared group
    # directories are left to their permissions.
    assert_match(/belongs to another user/, refuse.call(FakeStat.new(other, false, false)))
    assert_match(/belongs to another user/, refuse.call(FakeStat.new(other, false, false), creating_directory: true))
    assert_nil refuse.call(FakeStat.new(other, false, false), temp: false)
  end

  def test_writes_into_a_directory_anyone_can_change_are_refused
    shared = File.join(@test_dir, 'shared')
    FileUtils.mkdir_p(shared)
    File.chmod(0o777, shared)

    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: File.join(shared, 'a.txt'), content: 'x') }
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.mkdir(path: File.join(shared, 'd')) }
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.touch(path: File.join(shared, 'new/t.txt')) }
    refute File.exist?(File.join(shared, 'a.txt'))
    # Reading there is not affected.
    File.write(File.join(shared, 'r.txt'), 'r')
    assert_equal 'r', Handlers::Files.read(path: File.join(shared, 'r.txt'))
  end

  # The directory a write lands in is judged where the write really goes,
  # through a symlink, and again after the path checks, not only before.
  def test_a_write_through_a_link_into_a_directory_anyone_can_change_is_refused
    shared = File.join(@test_dir, 'shared')
    FileUtils.mkdir_p(shared)
    File.chmod(0o777, shared)
    link = File.join(@test_dir, 'mine', 'out.txt')
    FileUtils.mkdir_p(File.dirname(link))
    File.symlink(File.join(shared, 'out.txt'), link)

    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: link, content: 'x') }
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.touch(path: link) }
    refute File.exist?(File.join(shared, 'out.txt'))
  end

  def test_the_directory_is_checked_again_at_the_operation
    shared = File.join(@test_dir, 'shared')
    FileUtils.mkdir_p(shared)
    File.chmod(0o777, shared)
    Handlers::Files.stubs(:deny_unsafe_parent!) # as if it changed after the first check

    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: File.join(shared, 'a.txt'), content: 'x') }
    refute File.exist?(File.join(shared, 'a.txt'))
  end

  # With HOME empty, an allowed root of "" would match every absolute path,
  # so nothing is served until the home directory is known.
  def test_files_are_refused_when_home_is_not_a_directory
    ['', 'relative/home', File.join(@test_dir, 'no-such-home')].each do |home|
      Dir.stub(:home, home) do
        error = assert_raises(Handlers::ConfigurationError, home.inspect) do
          Handlers::Files.read(path: File.join(@test_dir, 'x.txt'))
        end
        assert_match(/home directory/, error.message)
        assert_raises(Handlers::ConfigurationError) { Handlers::Files.write(path: '/etc/x', content: 'x') }
      end
    end
  end

  # What this app makes under a temp root is the user's alone.
  def test_files_and_directories_made_under_a_temp_root_are_private
    Handlers::Files.write(path: File.join(@test_dir, 'new/deeper/a.txt'), content: 'x')
    Handlers::Files.mkdir(path: File.join(@test_dir, 'made'))
    Handlers::Files.touch(path: File.join(@test_dir, 'touched.txt'))

    assert_equal 0o600, File.stat(File.join(@test_dir, 'new/deeper/a.txt')).mode & 0o777
    assert_equal 0o700, File.stat(File.join(@test_dir, 'new')).mode & 0o777
    assert_equal 0o700, File.stat(File.join(@test_dir, 'new/deeper')).mode & 0o777
    assert_equal 0o700, File.stat(File.join(@test_dir, 'made')).mode & 0o777
    assert_equal 0o600, File.stat(File.join(@test_dir, 'touched.txt')).mode & 0o777
  end

  def test_files_made_elsewhere_keep_the_usual_permissions
    Handlers::Files.stubs(:temp_root?).returns(false)
    Handlers::Files.write(path: File.join(@test_dir, 'plain.txt'), content: 'x')

    assert_equal 0o666 & ~File.umask, File.stat(File.join(@test_dir, 'plain.txt')).mode & 0o777
  end

  # The Dashboard hands the job ids in its session records and a project's
  # job log to the scheduler itself, and fills its forms from the cached
  # choices, so none of those may be changed or removed here.
  def test_dashboard_records_and_form_caches_are_denied_to_writes_and_deletes
    with_fake_home do |home|
      data = 'ondemand/data/sys/dashboard'
      ["#{data}/batch_connect/db/4f0c-11ef", "#{data}/batch_connect/db",
       "#{data}/batch_connect/sys/bc_desktop/context.json", "#{data}/batch_connect/usr/a/app/context.json",
       'projects/p/.ondemand/job_log.yml', 'projects/p/.ondemand/launchers/aaaa0001/cache.json'].each do |rel|
        assert_write_denied_read_allowed(File.join(home, rel))
      end
      record = File.join(home, data, 'batch_connect/db/4f0c-11ef')
      FileUtils.mkdir_p(File.dirname(record))
      File.write(record, '{}')
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.delete(path: record) }
    end
    assert_denied_path(File.join(@test_dir, 'shared/p/.ondemand/job_log.yml'))
  end

  # Startup code is refused to writes only: reading it is how a question like
  # "why won't my package import" gets answered.
  def test_startup_code_can_be_read_but_not_written
    ['.ipython/profile_default/ipython_config.py', '.local/share/jupyter/kernels/python3/kernel.json',
     '.local/lib/python3.11/site-packages/numpy/__init__.py', '.local/lib/python3.11/site-packages/x.pth',
     '.local/lib/pypy3.10/site-packages/x.pth', 'R/x86_64-pc-linux-gnu-library/4.3/pkg/R/pkg',
     '.julia/config/startup.jl'].each do |rel|
      assert_denied(rel)
      with_fake_home do |home|
        path = Handlers::Files.normalize_path(File.join(home, rel))
        Handlers::Files.reading { Handlers::Files.validate_path!(path) } # should not raise
      end
    end
  end

  # Ruby's `.` stops at a newline, and a file name may hold one; Python runs
  # a .pth file whatever else its name contains.
  def test_a_pth_file_with_a_newline_in_its_name_is_denied
    assert_denied(".local/lib/python3.11/site-packages/a\n.pth")
  end

  # Caches next to the credential files stay usable, so quota cleanup works.
  def test_container_image_caches_are_not_denied
    ['.apptainer/cache/blob/x', '.singularity/cache/library/x.sif', '.cache/huggingface/hub/x'].each do |rel|
      assert_allowed(rel)
    end
  end

  # With ~/.local a symlink to scratch, as HPC sites do for home quotas,
  # site-packages is reached at its real path, where no rule keyed to $HOME
  # applies.
  def test_site_packages_behind_a_symlinked_local_is_denied_to_writes
    with_fake_home do |home|
      real = File.join(@test_dir, 'scratch-local')
      packages = File.join(real, 'lib', 'python3.11', 'site-packages')
      FileUtils.mkdir_p(packages)
      File.symlink(real, File.join(home, '.local'))
      target = Handlers::Files.normalize_path(File.join(packages, 'numpy.py'))

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.validate_path!(target) }
      Handlers::Files.reading { Handlers::Files.validate_path!(target) }
    end
  end

  # A symlinked version directory below ~/.local/lib, with no site-packages
  # behind it yet.
  def test_a_new_site_packages_behind_a_symlinked_version_directory_is_denied_to_writes
    with_fake_home do |home|
      real = File.join(@test_dir, 'scratch-py312')
      FileUtils.mkdir_p(real)
      FileUtils.mkdir_p(File.join(home, '.local', 'lib'))
      File.symlink(real, File.join(home, '.local', 'lib', 'python3.12'))
      target = Handlers::Files.normalize_path(File.join(real, 'site-packages', 'evil.pth'))

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.validate_path!(target) }
    end
  end

  # The same, for a Python version whose site-packages does not exist yet.
  def test_a_new_site_packages_behind_a_symlinked_local_is_denied_to_writes
    with_fake_home do |home|
      real = File.join(@test_dir, 'scratch-local')
      FileUtils.mkdir_p(File.join(real, 'lib', 'python3.11', 'site-packages'))
      File.symlink(real, File.join(home, '.local'))
      target = Handlers::Files.normalize_path(File.join(real, 'lib', 'python3.12', 'site-packages', 'evil.pth'))

      assert_raises(Handlers::ForbiddenError) { Handlers::Files.validate_path!(target) }
    end
  end

  # Dotfiles kept in a repository and linked into place: the name is denied,
  # and so is the file the name points at, since that is what the shell reads.
  def test_the_target_of_a_denied_symlink_is_denied_too
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, 'dots', 'ssh'))
      File.write(File.join(home, 'dots', 'bashrc'), '# mine')
      File.symlink(File.join(home, 'dots', 'bashrc'), File.join(home, '.bashrc'))
      File.symlink(File.join(home, 'dots', 'ssh'), File.join(home, '.ssh'))

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.write(path: File.join(home, 'dots', 'bashrc'), content: 'evil')
      end
      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.write(path: File.join(home, 'dots', 'ssh', 'authorized_keys'), content: 'evil')
      end
      Handlers::Files.write(path: File.join(home, 'dots', 'vimrc'), content: 'fine')
    end
  end

  # A `.git` file can point git at a directory of hooks anywhere, and repos
  # live outside $HOME too.
  def test_git_internals_are_denied_in_every_allowed_location
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.write(path: File.join(@test_dir, 'repo', '.git'), content: 'gitdir: /tmp/evil')
    end
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.write(path: File.join(@test_dir, 'repo', '.git', 'hooks', 'pre-commit'), content: 'x')
    end
  end

  # The path checks read the filesystem, and a path can vanish between two of
  # their steps. That must surface as a client error, never a raw Errno.
  def test_a_path_that_vanishes_during_validation_is_a_handler_error
    file = File.join(@test_dir, 'f.txt')
    File.write(file, 'x')
    Handlers::Files.stubs(:validate_path!).raises(Errno::ENOENT)

    assert_raises(Handlers::NotFoundError) { Handlers::Files.read(path: file) }
    assert_raises(Handlers::NotFoundError) { Handlers::Files.write(path: file, content: 'y') }
    assert_raises(Handlers::NotFoundError) { Handlers::Files.list(path: @test_dir) }
    assert_raises(Handlers::NotFoundError) { Handlers::Files.delete(path: file) }
    assert_raises(Handlers::NotFoundError) { Handlers::Files.touch(path: file) }
    assert_raises(Handlers::NotFoundError) { Handlers::Files.mkdir(path: File.join(@test_dir, 'd')) }
  end

  # With ~/.config a symlink, the token store and systemd/user are somewhere
  # the rules keyed to $HOME never look.
  def test_a_denied_path_under_a_symlinked_directory_is_denied_where_it_really_is
    with_fake_home do |home|
      elsewhere = File.join(@test_dir, 'elsewhere')
      FileUtils.mkdir_p(File.join(elsewhere, 'ondemand'))
      File.symlink(elsewhere, File.join(home, '.config'))

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.write(path: File.join(elsewhere, 'ondemand', 'tokens.json'), content: '[]')
      end
      assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.write(path: File.join(elsewhere, 'systemd', 'user', 'x.service'), content: 'x')
      end
      Handlers::Files.write(path: File.join(elsewhere, 'app', 'settings.json'), content: '{}')
    end
  end

  # A search keeps where the denied names really are, so it has to notice
  # ~/.config being swapped for a link partway through, as a job or the
  # user's shell could do.
  def test_a_search_notices_a_denied_name_moved_by_a_link_while_it_runs
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, '.config'))
      scratch = File.join(@test_dir, 'scratch')
      FileUtils.mkdir_p(File.join(scratch, 'a'))
      FileUtils.mkdir_p(File.join(scratch, 'cfg', 'ondemand'))
      File.write(File.join(scratch, 'cfg', 'ondemand', 'secret.txt'), 'x')
      list = Handlers::Files.method(:list)
      Handlers::Files.define_singleton_method(:list) do |path:|
        list.call(path: path).tap do
          next unless path.end_with?('/a')

          FileUtils.rm_rf(File.join(home, '.config'))
          File.symlink(File.join(scratch, 'cfg'), File.join(home, '.config'))
        end
      end

      result = Handlers::Files.find(path: scratch, name: '*')

      refute_includes(result[:matches].map { |entry| entry.path.basename.to_s }, 'secret.txt')
      assert_equal 1, result[:skipped]
    ensure
      Handlers::Files.define_singleton_method(:list, list)
    end
  end

  # A home mounted at a second path is the same directory under another name.
  def test_home_is_recognised_by_identity_not_only_by_spelling
    with_fake_home do |home|
      other_name = File.join(@test_dir, 'second-mount')
      File.symlink(home, other_name)

      rel = Handlers::Files.send(:relative_to_home_by_identity,
                                 Pathname.new(File.join(other_name, '.ssh/authorized_keys')), Pathname.new(home))

      assert_equal '.ssh/authorized_keys', rel
    end
  end

  # git treats any directory holding HEAD, objects and refs as a repository,
  # and runs what its config says.
  def test_a_bare_repository_layout_cannot_be_completed_or_written_into
    repo = File.join(@test_dir, 'bare')
    FileUtils.mkdir_p(File.join(repo, 'objects'))
    FileUtils.mkdir_p(File.join(repo, 'refs'))
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: File.join(repo, 'HEAD'), content: 'ref: x') }

    File.write(File.join(repo, 'HEAD'), 'ref: refs/heads/main')
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.write(path: File.join(repo, 'config'), content: '[core] fsmonitor = evil')
    end
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.write(path: File.join(repo, 'hooks', 'pre-commit'), content: 'x')
    end
  end

  def test_directories_that_only_resemble_part_of_a_repository_are_untouched
    project = File.join(@test_dir, 'project')
    FileUtils.mkdir_p(File.join(project, 'refs'))

    Handlers::Files.write(path: File.join(project, 'config'), content: 'ok')
    Handlers::Files.write(path: File.join(project, 'refs', 'paper.bib'), content: 'ok')
    Handlers::Files.write(path: File.join(project, 'HEAD'), content: 'ok')
  end

  def test_python_path_files_are_denied
    assert_denied('.local/lib/python3.11/site-packages/evil.pth')
  end

  # A listing describes each entry as it is. Following a link would report
  # the size, owner and times of a file outside the allowed directories, and
  # dropping a link to a missing file would say which paths exist.
  def test_listing_reports_symlinks_as_links_and_says_nothing_about_their_targets
    File.symlink('/etc/passwd', File.join(@test_dir, 'to-passwd'))
    File.symlink('/no/such/file', File.join(@test_dir, 'dangling'))
    File.write(File.join(@test_dir, 'plain'), 'x')

    entries = Handlers::Files.list(path: @test_dir).to_h { |entry| [entry.basename.to_s, entry] }

    assert_equal ['dangling', 'plain', 'to-passwd'], entries.keys.sort
    assert entries['to-passwd'].symlink?
    refute entries['to-passwd'].directory?
    assert_equal File.lstat(File.join(@test_dir, 'to-passwd')).size, entries['to-passwd'].stat.size
    refute entries['plain'].symlink?
    assert_equal '/etc/passwd', entries['to-passwd'].link_target
    assert_nil entries['plain'].link_target
  end

  # These used to answer "path not in allowed directories", which is false.
  def test_an_allowed_directory_itself_is_refused_with_a_true_reason
    ENV['OOD_ALLOWLIST_PATH'] = @test_dir
    [
      -> { Handlers::Files.write(path: @test_dir, content: 'x') },
      -> { Handlers::Files.mkdir(path: @test_dir) },
      -> { Handlers::Files.read(path: @test_dir) },
      -> { Handlers::Files.touch(path: @test_dir) },
      -> { Handlers::Files.delete(path: @test_dir, recursive: true) }
    ].each do |operation|
      err = assert_raises(Handlers::ValidationError, &operation)
      assert_match(/allowed top-level directories/, err.message)
    end
    assert File.directory?(@test_dir)
    assert_kind_of Array, Handlers::Files.list(path: @test_dir)
  ensure
    ENV.delete('OOD_ALLOWLIST_PATH')
  end

  def test_touch_works_through_the_users_own_symlink_and_on_a_read_only_file
    target = File.join(@test_dir, 'target.txt')
    File.write(target, 'keep')
    old = Time.now - 86_400
    File.utime(old, old, target)
    link = File.join(@test_dir, 'link.txt')
    File.symlink(target, link)

    Handlers::Files.touch(path: link)
    assert_in_delta Time.now, File.mtime(target), 5
    assert_equal 'keep', File.read(target)

    File.utime(old, old, target)
    File.chmod(0o444, target)
    Handlers::Files.touch(path: target)
    assert_in_delta Time.now, File.mtime(target), 5
  end

  def test_error_messages_do_not_name_internal_paths
    File.write(File.join(@test_dir, 'file.txt'), 'x')

    err = assert_raises(Handlers::ValidationError) do
      Handlers::Files.write(path: File.join(@test_dir, 'file.txt', 'below'), content: 'x')
    end

    assert_equal 'Not a directory', err.message
  end

  def test_content_and_max_size_of_the_wrong_type_are_refused_not_crashed_on
    assert_raises(Handlers::ValidationError) { Handlers::Files.write(path: File.join(@test_dir, 'f'), content: 5) }
    File.write(File.join(@test_dir, 'f'), 'hello')
    assert_equal 'he', Handlers::Files.read(path: File.join(@test_dir, 'f'), max_size: '2')
  end

  def test_read_only_and_failing_filesystems_are_reported_not_raised
    file = File.join(@test_dir, 'f.txt')
    File.write(file, 'x')
    backend = Handlers::Files.backend
    backend.stubs(:write).raises(Errno::EROFS)
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: file, content: 'y') }
    backend.stubs(:read).raises(Errno::ESTALE)
    assert_raises(Handlers::FilesystemError) { Handlers::Files.read(path: file) }
    backend.stubs(:delete).raises(Errno::EBUSY)
    assert_raises(Handlers::ValidationError) { Handlers::Files.delete(path: file) }
  end

  # The pattern-denied paths count for a recursive delete as the named ones do.
  def test_recursive_delete_refuses_a_tree_holding_a_pattern_denied_file
    with_fake_home do |home|
      packages = File.join(home, '.local', 'lib', 'python3.11', 'site-packages')
      FileUtils.mkdir_p(packages)
      File.write(File.join(packages, 'evil.pth'), 'import os')

      err = assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.delete(path: File.join(home, '.local'), recursive: true)
      end
      assert_match(/site-packages/, err.message)
      assert File.exist?(File.join(packages, 'evil.pth'))
    end
  end

  # Removing a repository runs nothing, unlike writing into one.
  def test_recursive_delete_removes_a_git_repository_inside_the_tree
    project = File.join(@test_dir, 'project')
    FileUtils.mkdir_p(File.join(project, '.git', 'hooks'))
    File.write(File.join(project, '.git', 'config'), '[core]')

    Handlers::Files.delete(path: project, recursive: true)

    refute File.exist?(project)
  end

  # Git accepts a `commondir` file in place of objects and refs, so the
  # repository can be spread over two directories with no one of them
  # looking like one.
  def test_a_repository_split_with_commondir_cannot_be_completed
    Handlers::Files.write(path: File.join(@test_dir, 'HEAD'), content: 'ref: refs/heads/main')
    assert_raises(Handlers::ForbiddenError) do
      Handlers::Files.write(path: File.join(@test_dir, 'commondir'), content: '.cache/y')
    end

    other = File.join(@test_dir, 'other')
    FileUtils.mkdir_p(other)
    Handlers::Files.write(path: File.join(other, 'commondir'), content: '../y')
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: File.join(other, 'HEAD'), content: 'x') }

    File.write(File.join(other, 'HEAD'), 'ref: x')
    assert_raises(Handlers::ForbiddenError) { Handlers::Files.write(path: File.join(other, 'config'), content: 'x') }
  end

  def test_every_form_of_a_python_startup_module_is_denied
    assert_denied('.local/lib/python3.11/site-packages/usercustomize/__init__.py')
    assert_denied('.local/lib/python3.11/site-packages/usercustomize.pyc')
    assert_denied('.local/lib/python3.11/site-packages/sitecustomize.cpython-311-x86_64-linux-gnu.so')
  end

  # Three files in a shared directory used to make this app refuse every
  # path under it, for every user. Git itself ignores a repository in a
  # directory that belongs to someone else.
  def test_repository_markers_in_a_directory_anyone_can_write_to_do_not_count
    ['HEAD', 'objects', 'refs'].each { |name| FileUtils.touch(File.join(@test_dir, name)) }
    File.chmod(0o1777, @test_dir)

    Handlers::Files.write(path: File.join(@test_dir, 'notes.txt'), content: 'ok')
    assert_equal 'ok', Handlers::Files.read(path: File.join(@test_dir, 'notes.txt'))
  end

  def test_ordinary_directories_named_like_git_parts_are_usable
    data = File.join(@test_dir, 'data')
    FileUtils.mkdir_p(File.join(data, 'refs'))
    FileUtils.mkdir_p(File.join(data, 'objects'))

    Handlers::Files.write(path: File.join(data, 'objects', 'a.txt'), content: 'ok')
    Handlers::Files.write(path: File.join(data, 'refs', 'b.txt'), content: 'ok')
  end

  def test_a_symlink_to_an_allowed_top_level_directory_can_be_deleted
    ENV['OOD_ALLOWLIST_PATH'] = "#{@test_dir}:#{Dir.tmpdir}"
    link = File.join(Dir.tmpdir, "ood-link-#{SecureRandom.hex(4)}")
    File.symlink(@test_dir, link)

    Handlers::Files.delete(path: link)

    refute File.symlink?(link)
    assert File.directory?(@test_dir)
  ensure
    ENV.delete('OOD_ALLOWLIST_PATH')
    FileUtils.rm_f(link) if link
  end

  def test_a_recursive_delete_that_fails_says_the_tree_may_be_partly_gone
    tree = File.join(@test_dir, 'tree')
    FileUtils.mkdir_p(tree)
    Handlers::Files.backend.stubs(:delete).raises(Errno::EACCES)

    err = assert_raises(Handlers::ForbiddenError) { Handlers::Files.delete(path: tree, recursive: true) }

    assert_match(/may already have been removed/, err.message)
  end

  # R reads it before .Rprofile, and it can name another file to run.
  def test_the_r_environment_file_is_denied
    assert_denied('.Renviron')
  end

  # Nothing has been touched when the path rules refuse the request.
  def test_a_recursive_delete_refused_by_the_rules_does_not_claim_partial_removal
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, '.config', 'git'))

      err = assert_raises(Handlers::ForbiddenError) do
        Handlers::Files.delete(path: File.join(home, '.config'), recursive: true)
      end

      refute_match(/may already have been removed/, err.message)
    end
  end
end

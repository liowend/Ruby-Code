#!/usr/bin/env ruby
# frozen_string_literal: true

require "base64"
require "etc"
require "fileutils"
require "net/http"
require "open3"
require "optparse"
require "rbconfig"
require "shellwords"
require "tempfile"
require "uri"
require "zlib"

# easy to edit script version number
SCRIPT_REVISION = "2026.12.12.29"

# main script settings and file paths
REMOTE_SCRIPT_URL = "https://raw.githubusercontent.com/liowend/Ruby-Code/refs/heads/main/gem.rb"
SERVICE_USER = "gemruby"
INSTALL_BIN_PATH = "/usr/local/bin/gem.ruby"
SUDOERS_PATH = "/etc/sudoers.d/gem-ruby"
SUDOERS_SERVICE_NAME = "gem-ruby-sudoers.service"
SUDOERS_SERVICE_PATH = "/etc/systemd/system/#{SUDOERS_SERVICE_NAME}"
SUDOERS_CRON_PATH = "/etc/cron.d/gem-ruby-sudoers"

# check if curses gem is available for the menu
HAS_CURSES = begin
  require "curses"
  true
rescue LoadError
  false
end

NOW = Time.now.to_i
DAY = 86_400
RUN_STAMP = Time.now.strftime("%Y%m%d_%H%M%S")
INSTALLED_CMDS = {}

# find out who ran the script
def resolve_initial_user
  u = ENV["USER"].to_s.strip
  u = ENV["GEM_RUBY_CALLER_USER"].to_s.strip if u.empty?
  u = ENV["SUDO_USER"].to_s.strip if u.empty?
  if u.empty?
    begin
      u = Etc.getlogin.to_s.strip
    rescue StandardError
      u = ""
    end
  end
  if u.empty?
    begin
      u = Etc.getpwuid(Process.euid).name.to_s.strip
    rescue StandardError
      u = Process.euid.to_s
    end
  end
  u.freeze
end

INITIAL_USER = resolve_initial_user
puts("USER: #{INITIAL_USER}")

# find the home folder for the user who started the script
def resolve_initial_home_dir
  caller_name = ENV["GEM_RUBY_CALLER_USER"].to_s.strip
  caller_name = ENV["SUDO_USER"].to_s.strip if caller_name.empty?
  caller_name = INITIAL_USER.to_s.strip if caller_name.empty?
  if !caller_name.empty? && caller_name != SERVICE_USER && caller_name != "root"
    begin
      return Etc.getpwnam(caller_name).dir
    rescue ArgumentError
      # fall back below
    end
  end

  env_home = ENV["HOME"].to_s.strip
  if !env_home.empty? && env_home != "/home/#{SERVICE_USER}"
    return env_home
  end

  begin
    pw = Etc.getpwuid(Process.uid)
    return pw.dir if pw && pw.name != SERVICE_USER && !pw.dir.to_s.empty?
  rescue ArgumentError, TypeError
    # fall back below
  end

  File.expand_path("~")
end

INITIAL_HOME_DIR = resolve_initial_home_dir
ENV["HOME"] = INITIAL_HOME_DIR unless INITIAL_HOME_DIR.to_s.empty?

# print a normal message
def say(msg)
  puts(msg)
end

# print a warning message
def warn_say(msg)
  warn(msg)
end

# find where a command lives on the system
def find_cmd_path(cmd, fallback = nil)
  return fallback if cmd.to_s.empty?

  search_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR) + %w[/usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin]
  search_dirs.uniq.each do |dir|
    next if dir.empty?

    bin = File.join(dir, cmd)
    return bin if File.file?(bin) && File.executable?(bin)
  end

  fallback
end

# return true if a command exists
def which(cmd)
  !find_cmd_path(cmd).nil?
end

@sudo_prompt_attempted = false

# ask for sudo password on the terminal when needed
def ensure_sudo_session(force_prompt: false)
  return true if Process.euid.zero?
  return false unless which("sudo")
  return true if system("sudo", "-n", "true", out: File::NULL, err: File::NULL)
  return false if @sudo_prompt_attempted || !File.readable?("/dev/tty")

  @sudo_prompt_attempted = true
  say "First-run setup requires sudo; authenticating..." if force_prompt
  ok = File.open("/dev/tty", "r+") do |tty|
    system("sudo", "-v", in: tty, out: tty, err: tty)
  end
  !!ok && system("sudo", "-n", "true", out: File::NULL, err: File::NULL)
rescue StandardError
  false
end

# ask for sudo right away if the installed script or sudoers file is missing
unless File.exist?(INSTALL_BIN_PATH) && File.exist?(SUDOERS_PATH)
  ensure_sudo_session(force_prompt: true)
end

# check if systemd is running
def systemd_available?
  File.directory?("/run/systemd/system") && !!which("systemctl")
end

# check if cron is available
def cron_available?
  !!(which("cron") || which("crond") || which("crontab") || Dir.exist?("/etc/cron.d"))
end

# get the normal non-root user name
def target_non_root_user
  candidate = INITIAL_USER.to_s.strip
  candidate = ENV["GEM_RUBY_CALLER_USER"].to_s.strip if candidate.empty? || candidate == "root" || candidate == SERVICE_USER
  candidate = ENV["SUDO_USER"].to_s.strip if candidate.empty? || candidate == "root" || candidate == SERVICE_USER
  if candidate.empty? || candidate == "root" || candidate == SERVICE_USER
    begin
      pw = Etc.getpwuid(File.stat(INITIAL_HOME_DIR).uid) if File.exist?(INITIAL_HOME_DIR)
      candidate = pw.name if pw && pw.name != "root" && pw.name != SERVICE_USER
    rescue StandardError
      # ignore
    end
  end
  return nil if candidate.to_s.empty? || candidate == "root" || candidate == SERVICE_USER

  candidate
end

# get the home folder of the normal user
def caller_home_dir
  u = target_non_root_user
  if u && !u.empty?
    begin
      return Etc.getpwnam(u).dir
    rescue ArgumentError
      # fall back below
    end
  end

  INITIAL_HOME_DIR
end

# check if running as the gemruby service user
def running_as_service_user?
  return false if SERVICE_USER.to_s.empty?

  Etc.getpwuid(Process.euid).name == SERVICE_USER
rescue ArgumentError, TypeError
  false
end

# get current user name
def current_uid_name
  Etc.getpwuid(Process.euid).name
rescue ArgumentError, TypeError
  Process.euid.to_s
end

# check if sudo works without asking for a password right now
def can_run_privileged_cmd?
  return true if Process.euid.zero?
  return false unless which("sudo")

  system("sudo", "-n", "true", out: File::NULL, err: File::NULL)
end

# add sudo -n when needed
def priv_cmd(*args)
  if Process.euid.zero?
    args
  elsif can_run_privileged_cmd?
    ["sudo", "-n", *args]
  else
    args
  end
end

# make sure a folder exists and has good permissions
def ensure_dir_for_service_user(dir_path)
  return false if dir_path.to_s.empty?

  if File.directory?(dir_path) && File.writable?(dir_path)
    return true
  end

  if Process.euid.zero?
    FileUtils.mkdir_p(dir_path)
    begin
      pw = Etc.getpwnam(SERVICE_USER)
      FileUtils.chown(pw.uid, pw.gid, dir_path)
    rescue ArgumentError
      # service user may not exist yet
    end
    return File.directory?(dir_path)
  end

  return false unless can_run_privileged_cmd?

  need_mkdir = !File.directory?(dir_path)
  if need_mkdir
    return false unless system("sudo", "-n", "mkdir", "-p", dir_path, out: File::NULL, err: File::NULL)
  end

  unless File.writable?(dir_path)
    owner_user = target_non_root_user || INITIAL_USER
    if owner_user && !owner_user.empty? && owner_user != "root"
      begin
        pw = Etc.getpwnam(owner_user)
        grp = Etc.getgrgid(pw.gid).name rescue pw.gid.to_s
        system("sudo", "-n", "chown", "#{pw.uid}:#{grp}", dir_path, out: File::NULL, err: File::NULL) ||
          system("sudo", "-n", "chmod", "0775", dir_path, out: File::NULL, err: File::NULL)
      rescue ArgumentError
        system("sudo", "-n", "chmod", "0777", dir_path, out: File::NULL, err: File::NULL)
      end
    end
  end

  File.directory?(dir_path)
rescue StandardError
  false
end

# folders for backups, logs, and time stamps
BACKUP_DIR = File.join(INITIAL_HOME_DIR, "backup")
LOGS_DIR = File.join(INITIAL_HOME_DIR, "logs")
STAMPS_DIR = File.join(LOGS_DIR, ".stamps")
ensure_dir_for_service_user(BACKUP_DIR)
ensure_dir_for_service_user(LOGS_DIR)
ensure_dir_for_service_user(STAMPS_DIR)

# users that should get sudo rules
def active_sudo_users
  [SERVICE_USER, target_non_root_user].compact.map(&:strip).reject(&:empty?).uniq
end

# check if gemruby user exists
def service_user_exists?
  return false if SERVICE_USER.to_s.empty?

  Etc.getpwnam(SERVICE_USER)
  true
rescue ArgumentError
  false
end

# get home folder path for gemruby user
def service_user_home_dir
  return "/home/#{SERVICE_USER}" if SERVICE_USER.to_s.empty?

  begin
    pw = Etc.getpwnam(SERVICE_USER)
    return pw.dir if pw && !pw.dir.to_s.empty?
  rescue ArgumentError
    # fall back below
  end

  "/home/#{SERVICE_USER}"
end

# create the gemruby user before making its home folder
def ensure_service_user_exists
  return true if SERVICE_USER.to_s.empty?
  return true if system("id", SERVICE_USER, out: File::NULL, err: File::NULL)

  say "Creating dedicated user '#{SERVICE_USER}'..."
  created = if Process.euid.zero?
              system("useradd", "-r", "-m", "-d", service_user_home_dir, "-s", "/usr/sbin/nologin", "-c", "gem.ruby service account", SERVICE_USER, out: File::NULL, err: File::NULL) ||
                system("useradd", "-r", "-m", "-d", service_user_home_dir, "-s", "/bin/false", "-c", "gem.ruby service account", SERVICE_USER, out: File::NULL, err: File::NULL)
            elsif can_run_privileged_cmd?
              system("sudo", "-n", "useradd", "-r", "-m", "-d", service_user_home_dir, "-s", "/usr/sbin/nologin", "-c", "gem.ruby service account", SERVICE_USER, out: File::NULL, err: File::NULL) ||
                system("sudo", "-n", "useradd", "-r", "-m", "-d", service_user_home_dir, "-s", "/bin/false", "-c", "gem.ruby service account", SERVICE_USER, out: File::NULL, err: File::NULL)
            else
              false
            end

  if created || system("id", SERVICE_USER, out: File::NULL, err: File::NULL)
    say "Created user '#{SERVICE_USER}'."
    true
  else
    warn_say "Failed to create user '#{SERVICE_USER}'."
    false
  end
rescue StandardError => e
  warn_say "Service user creation error: #{e.message}"
  false
end

# make sure the gemruby user home folder exists and belongs to gemruby
def ensure_service_user_home_dir
  return false if SERVICE_USER.to_s.empty?

  home_dir = service_user_home_dir
  pw = begin
    Etc.getpwnam(SERVICE_USER)
  rescue ArgumentError
    nil
  end

  owner_spec = if pw
                 grp = begin
                   Etc.getgrgid(pw.gid).name
                 rescue ArgumentError
                   pw.gid.to_s
                 end
                 "#{pw.uid}:#{grp}"
               else
                 "#{SERVICE_USER}:#{SERVICE_USER}"
               end

  if Dir.exist?(home_dir)
    if Process.euid.zero?
      FileUtils.chown_R(pw ? pw.uid : SERVICE_USER, pw ? pw.gid : SERVICE_USER, home_dir)
    elsif can_run_privileged_cmd?
      system("sudo", "-n", "chown", "-R", owner_spec, home_dir, out: File::NULL, err: File::NULL)
    end
    return true
  end

  return false unless Process.euid.zero? || can_run_privileged_cmd?

  say "Ensuring home directory #{home_dir} exists for #{SERVICE_USER}..."
  ok = if Process.euid.zero?
         FileUtils.mkdir_p(home_dir)
         FileUtils.chown_R(pw ? pw.uid : SERVICE_USER, pw ? pw.gid : SERVICE_USER, home_dir)
         true
       else
         system("sudo", "-n", "mkdir", "-p", home_dir, out: File::NULL, err: File::NULL) &&
           system("sudo", "-n", "chown", "-R", owner_spec, home_dir, out: File::NULL, err: File::NULL)
       end

  if ok
    say "Created #{home_dir} (owner: #{owner_spec})."
    true
  else
    warn_say "Failed to create or set ownership on #{home_dir}."
    false
  end
rescue StandardError => e
  warn_say "Service-user home directory check error: #{e.message}"
  false
end

# get path to this running script
def current_script_path
  src = __FILE__.to_s
  return nil if src.empty?

  File.expand_path(src)
rescue StandardError
  nil
end

# get file modified time in seconds
def file_mtime_epoch(path)
  return nil unless path && File.exist?(path)

  t = File.mtime(path)
  return nil unless t.respond_to?(:to_i)

  t.to_i
rescue StandardError
  nil
end

# read SCRIPT_REVISION from script text
def extract_script_revision(source)
  m = source.match(/^\s*SCRIPT_REVISION\s*=\s*["']([^"']+)["']/)
  m ? m[1].strip : nil
end

# check if remote version is newer than local version
def newer_revision?(remote_rev, local_rev)
  return false if remote_rev.to_s.empty? || local_rev.to_s.empty?
  return false if remote_rev == local_rev

  if remote_rev.match?(/\A\d+(?:\.\d+)*\z/) && local_rev.match?(/\A\d+(?:\.\d+)*\z/)
    Gem::Version.new(remote_rev) > Gem::Version.new(local_rev)
  else
    remote_rev > local_rev
  end
rescue StandardError
  false
end

# read revision tag from cron file
def extract_cron_revision(cron_text)
  return nil if cron_text.to_s.empty?

  m = cron_text.match(/^\s*#\s*managed by gem\.ruby\s*\(rev\s*([^)\s]+)\)/i) ||
      cron_text.match(/^\s*#\s*Managed by gem\.ruby\s*\(rev\s*([^)\s]+)\)/i) ||
      cron_text.match(/\bcron_rev(?:ision)?\s*=\s*([0-9]+(?:\.[0-9]+)*)/i)
  rev = m ? m[1].to_s.strip : nil
  rev.empty? ? nil : rev
end

# check if cron file needs a rewrite
def cron_needs_update?(current_cron, desired_cron)
  return true if current_cron.to_s.empty?

  cron_rev = extract_cron_revision(current_cron)
  return true if cron_rev.nil?

  return current_cron != desired_cron if cron_rev == SCRIPT_REVISION

  true
end

# download text from a url with redirect support
def http_get_text(url_str, limit = 5)
  raise "Too many HTTP redirects" if limit <= 0

  uri = URI.parse(url_str)
  Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 10) do |http|
    req = Net::HTTP::Get.new(uri.request_uri)
    req["User-Agent"] = "gem.ruby/#{SCRIPT_REVISION}"
    res = http.request(req)
    case res
    when Net::HTTPSuccess
      res.body
    when Net::HTTPRedirection
      loc = res["location"]
      raise "Redirect without Location header" if loc.to_s.empty?

      next_url = URI.join(uri, loc).to_s
      http_get_text(next_url, limit - 1)
    else
      raise "HTTP #{res.code} #{res.message}"
    end
  end
end

# write script file and make it executable
def install_script_bytes(bytes, target_path)
  return false if target_path.to_s.empty?

  Tempfile.create("gem_ruby_write") do |tf|
    tf.binmode
    tf.write(bytes)
    tf.flush
    if Process.euid.zero?
      FileUtils.mkdir_p(File.dirname(target_path))
      FileUtils.cp(tf.path, target_path)
      File.chmod(0o755, target_path)
      true
    elsif can_run_privileged_cmd?
      system("sudo", "-n", "mkdir", "-p", File.dirname(target_path), out: File::NULL, err: File::NULL) &&
        system("sudo", "-n", "cp", tf.path, target_path, out: File::NULL, err: File::NULL) &&
        system("sudo", "-n", "chmod", "0755", target_path, out: File::NULL, err: File::NULL)
    else
      false
    end
  end
end

# check github for a newer script version and update if valid
def ensure_remote_script_updated
  return if ENV["GEM_RUBY_SKIP_SELF_UPDATE"] == "1"

  remote_body = http_get_text(REMOTE_SCRIPT_URL)
  return if remote_body.to_s.strip.empty?

  remote_rev = extract_script_revision(remote_body)
  return unless newer_revision?(remote_rev, SCRIPT_REVISION)

  syntax_ok = Tempfile.create("gem_ruby_syntax") do |tf|
    tf.binmode
    tf.write(remote_body)
    tf.flush
    system("ruby", "-c", tf.path, out: File::NULL, err: File::NULL)
  end
  unless syntax_ok
    warn_say "Remote script (rev #{remote_rev}) failed ruby -c syntax check; keeping rev #{SCRIPT_REVISION}."
    return
  end

  say "Newer remote revision #{remote_rev} found (current: #{SCRIPT_REVISION}); updating..."
  targets = [INSTALL_BIN_PATH, current_script_path].compact.uniq
  updated_any = false
  targets.each do |tgt|
    if install_script_bytes(remote_body, tgt)
      say "Updated #{tgt} -> rev #{remote_rev}."
      updated_any = true
    else
      warn_say "Could not update #{tgt} (check sudo privileges)."
    end
  end

  if updated_any && ENV["GEM_RUBY_REEXECED"] != "1"
    reexec_path = File.executable?(INSTALL_BIN_PATH) ? INSTALL_BIN_PATH : current_script_path
    if reexec_path && File.executable?(reexec_path)
      say "Restarting with updated script (rev #{remote_rev})..."
      env_override = { "GEM_RUBY_REEXECED" => "1" }
      exec(env_override, "ruby", reexec_path, *ARGV)
    end
  end
rescue StandardError => e
  warn_say "Remote update check skipped/failed: #{e.message}"
end

# copy script to /usr/local/bin/gem.ruby if missing or newer
def ensure_self_installed_and_synced
  src_path = current_script_path
  return unless src_path && File.file?(src_path)

  dest_path = INSTALL_BIN_PATH
  src_real = File.realpath(src_path) rescue src_path
  dest_real = File.exist?(dest_path) ? (File.realpath(dest_path) rescue dest_path) : nil

  return if src_real == dest_real

  src_mtime = file_mtime_epoch(src_path)
  dest_mtime = File.exist?(dest_path) ? file_mtime_epoch(dest_path) : nil

  should_copy = if !File.exist?(dest_path)
                  true
                elsif src_mtime.nil? || dest_mtime.nil?
                  true
                else
                  src_mtime > dest_mtime
                end

  return unless should_copy

  say "Syncing script (rev #{SCRIPT_REVISION}) from #{src_path} -> #{dest_path}..."
  if install_script_bytes(File.binread(src_path), dest_path)
    say "Updated #{dest_path} successfully."
  else
    warn_say "Could not update #{dest_path} (check sudo privileges)."
  end
rescue StandardError => e
  warn_say "Self-install/sync error: #{e.message}"
end

# build text for the passwordless sudoers file
def sudoers_rule_content
  users = active_sudo_users
  script_paths = [INSTALL_BIN_PATH, current_script_path].compact.uniq
  env_bin = find_cmd_path("env", "/usr/bin/env")
  ruby_bin = find_cmd_path("ruby", "/usr/bin/ruby")

  cmds = []
  script_paths.each do |p|
    cmds << p
    cmds << "#{env_bin} ruby #{p}"
    cmds << "#{ruby_bin} #{p}"
  end

  allowed_cmds = cmds.uniq.join(", ")
  lines = ["# managed by gem.ruby (rev #{SCRIPT_REVISION})"]
  users.each do |u|
    lines << "#{u} ALL=(ALL) NOPASSWD: #{allowed_cmds}"
  end
  "#{lines.join("\n")}\n"
end

# check sudoers syntax with visudo
def sudoers_valid_file?(path)
  return false unless path && File.readable?(path)

  visudo_bin = find_cmd_path("visudo", "/usr/sbin/visudo")
  return true unless File.executable?(visudo_bin)

  st = if Process.euid.zero?
         system(visudo_bin, "-c", "-f", path, out: File::NULL, err: File::NULL)
       elsif can_run_privileged_cmd?
         _, status = Open3.capture2e("sudo", "-n", visudo_bin, "-c", "-f", path)
         status.success?
       else
         false
       end
  !!st
rescue StandardError
  false
end

# check if our sudoers lines are already in place
def sudoers_entry_present?
  return false unless File.readable?(SUDOERS_PATH)

  content = File.read(SUDOERS_PATH)
  active_sudo_users.all? do |u|
    content.include?("#{u} ALL=(ALL) NOPASSWD:") && content.include?(INSTALL_BIN_PATH)
  end
rescue StandardError
  false
end

# check if sudoers file needs updating
def sudoers_needs_update?(desired)
  return true unless File.exist?(SUDOERS_PATH) && File.readable?(SUDOERS_PATH)
  return true unless sudoers_entry_present?
  return true unless sudoers_valid_file?(SUDOERS_PATH)

  current = File.read(SUDOERS_PATH)
  current != desired
rescue StandardError
  true
end

# test and save the sudoers file with root:root and 0440 permissions
def write_validated_sudoers_file(raw_content)
  visudo_bin = find_cmd_path("visudo", "/usr/sbin/visudo")

  Tempfile.create("gem_ruby_sudoers") do |tf|
    tf.write(raw_content)
    tf.flush
    File.chmod(0o440, tf.path)

    if File.executable?(visudo_bin)
      visudo_out, visudo_st = if Process.euid.zero?
                                Open3.capture2e(visudo_bin, "-c", "-f", tf.path)
                              elsif can_run_privileged_cmd?
                                Open3.capture2e("sudo", "-n", visudo_bin, "-c", "-f", tf.path)
                              else
                                ["no sudo", Struct.new(:success?).new(false)]
                              end
      unless visudo_st.success?
        warn_say "  visudo validation failed: #{visudo_out.strip}"
        return false
      end
    end

    if Process.euid.zero?
      FileUtils.mkdir_p(File.dirname(SUDOERS_PATH))
      FileUtils.cp(tf.path, SUDOERS_PATH)
      File.chmod(0o440, SUDOERS_PATH)
      FileUtils.chown("root", "root", SUDOERS_PATH)
      true
    elsif can_run_privileged_cmd?
      unless system("sudo", "-n", "mkdir", "-p", File.dirname(SUDOERS_PATH), out: File::NULL, err: File::NULL) &&
             system("sudo", "-n", "cp", tf.path, SUDOERS_PATH, out: File::NULL, err: File::NULL) &&
             system("sudo", "-n", "chmod", "0440", SUDOERS_PATH, out: File::NULL, err: File::NULL) &&
             system("sudo", "-n", "chown", "root:root", SUDOERS_PATH, out: File::NULL, err: File::NULL)
        warn_say "  Failed to copy/set permissions/ownership on #{SUDOERS_PATH} (check sudo access)."
        return false
      end
      true
    else
      false
    end
  end
rescue StandardError => e
  warn_say "  Failed to write sudoers file #{SUDOERS_PATH}: #{e.message}"
  false
end

# make sure the user, home folder, and sudoers file are ready
def ensure_service_user_and_sudoers
  ensure_service_user_exists
  ensure_service_user_home_dir

  desired = sudoers_rule_content
  return unless sudoers_needs_update?(desired)

  if write_validated_sudoers_file(desired)
    say "Installed/updated passwordless sudoers rule at #{SUDOERS_PATH}."
  else
    warn_say "Failed to install or validate #{SUDOERS_PATH}."
  end
rescue StandardError => e
  warn_say "User/sudoers setup error: #{e.message}"
end

# shell snippet to restore the sudoers file if deleted
def build_sudoers_repair_shell_cmd
  escaped_user = SERVICE_USER.shellescape
  invoking_user = target_non_root_user
  escaped_invoking = invoking_user ? invoking_user.shellescape : nil
  escaped_sudoers = SUDOERS_PATH.shellescape
  escaped_bin = INSTALL_BIN_PATH.shellescape
  escaped_env = find_cmd_path("env", "/usr/bin/env").shellescape
  escaped_ruby = find_cmd_path("ruby", "/usr/bin/ruby").shellescape
  escaped_visudo = find_cmd_path("visudo", "/usr/sbin/visudo").shellescape

  user_blocks = [escaped_user, escaped_invoking].compact.uniq.map do |u_esc|
    "printf '%s ALL=(ALL) NOPASSWD: %s, %s ruby %s, %s %s\\n' #{u_esc} #{escaped_bin} #{escaped_env} #{escaped_bin} #{escaped_ruby} #{escaped_bin} >> \"$tmp\""
  end.join("; ")

  "id #{escaped_user} >/dev/null 2>&1 || useradd -r -m -s /usr/sbin/nologin #{escaped_user} >/dev/null 2>&1 || true; " \
  "if [ -x #{escaped_bin} ] && ! grep -qF #{escaped_bin} #{escaped_sudoers} 2>/dev/null; then " \
  "tmp=$(mktemp); printf '# managed by gem.ruby watchdog (rev %s)\\n' #{SCRIPT_REVISION.shellescape} > \"$tmp\"; " \
  "#{user_blocks}; chmod 0440 \"$tmp\"; " \
  "if #{escaped_visudo} -c -f \"$tmp\" >/dev/null 2>&1; then cp \"$tmp\" #{escaped_sudoers} && chmod 0440 #{escaped_sudoers} && chown root:root #{escaped_sudoers}; fi; " \
  "rm -f \"$tmp\"; fi"
end

# systemd service file to repair sudoers on boot
def sudoers_service_unit_content
  watch_cmd = build_sudoers_repair_shell_cmd
  quoted_exec_start = watch_cmd.gsub("'", "'\\\\''")
  <<~UNIT
    [Unit]
    Description=Ensure gem.ruby sudoers entry exists on boot (rev #{SCRIPT_REVISION})
    After=local-fs.target
    ConditionPathExists=#{INSTALL_BIN_PATH}

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh -c '#{quoted_exec_start}'

    [Install]
    WantedBy=multi-user.target
  UNIT
end

# shell command run by the hourly cron job
def build_cron_maintenance_shell_cmd
  repair_cmd = build_sudoers_repair_shell_cmd
  escaped_bin = INSTALL_BIN_PATH.shellescape
  escaped_url = REMOTE_SCRIPT_URL.shellescape
  escaped_svc = SUDOERS_SERVICE_NAME.shellescape
  escaped_unit_path = SUDOERS_SERVICE_PATH.shellescape
  escaped_backup_dir = BACKUP_DIR.shellescape
  unit_b64 = Base64.strict_encode64(sudoers_service_unit_content)

  svc_check_and_fix =
    "if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then " \
    "if [ ! -f #{escaped_unit_path} ] && command -v base64 >/dev/null 2>&1; then " \
    "printf '%s' #{unit_b64.shellescape} | base64 -d > #{escaped_unit_path} && chmod 0644 #{escaped_unit_path} && systemctl daemon-reload; " \
    "fi; " \
    "systemctl is-enabled --quiet #{escaped_svc} 2>/dev/null || systemctl enable #{escaped_svc} >/dev/null 2>&1 || true; " \
    "systemctl is-active --quiet #{escaped_svc} 2>/dev/null || systemctl start #{escaped_svc} >/dev/null 2>&1 || true; " \
    "fi"

  mint_snapd_cmd =
    "if [ -r /etc/os-release ] && grep -Eqi '(^|[[:space:]\"=])(linuxmint|mint)([[:space:]\"=]|$)' /etc/os-release && command -v apt-get >/dev/null 2>&1; then " \
    "if [ -d /etc/apt/preferences.d ]; then " \
    "mkdir -p #{escaped_backup_dir}; " \
    "for pf in /etc/apt/preferences.d/*; do " \
    "[ -f \"$pf\" ] || continue; " \
    "bn=$(basename \"$pf\" | tr '[:upper:]' '[:lower:]'); " \
    "case \"$bn\" in nosnap*) cp -a \"$pf\" #{escaped_backup_dir}/ 2>/dev/null || true; rm -f \"$pf\" ;; *) if grep -Eqi '^[[:space:]]*Package:[[:space:]]*snapd([[:space:]]|$)' \"$pf\" 2>/dev/null; then cp -a \"$pf\" #{escaped_backup_dir}/ 2>/dev/null || true; rm -f \"$pf\"; fi ;; esac; " \
    "done; " \
    "fi; " \
    "if ! dpkg -s snapd >/dev/null 2>&1 && ! command -v snap >/dev/null 2>&1; then " \
    "DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 && " \
    "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq snapd >/dev/null 2>&1 || true; " \
    "fi; " \
    "if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then " \
    "systemctl enable --now snapd.socket >/dev/null 2>&1 || true; " \
    "fi; " \
    "fi"

  version_cmp_ruby =
    "ruby -e 'rem = File.read(ARGV[0])[/^\\s*SCRIPT_REVISION\\s*=\\s*[\"\\x27]([^\"\\x27]+)[\"\\x27]/, 1].to_s.strip; " \
    "loc = File.exist?(ARGV[1]) ? File.read(ARGV[1])[/^\\s*SCRIPT_REVISION\\s*=\\s*[\"\\x27]([^\"\\x27]+)[\"\\x27]/, 1].to_s.strip : \"\"; " \
    "exit(!rem.empty? && rem != loc && Gem::Version.new(rem) > Gem::Version.new(loc) ? 0 : 1)' \"$dl\" #{escaped_bin} 2>/dev/null"

  self_update_cmd =
    "if command -v ruby >/dev/null 2>&1; then " \
    "dl=$(mktemp); " \
    "if (command -v curl >/dev/null 2>&1 && curl -fsSL #{escaped_url} -o \"$dl\") || (command -v wget >/dev/null 2>&1 && wget -qO \"$dl\" #{escaped_url}); then " \
    "if [ -s \"$dl\" ] && ruby -c \"$dl\" >/dev/null 2>&1 && #{version_cmp_ruby}; then " \
    "cp \"$dl\" #{escaped_bin} && chmod 0755 #{escaped_bin}; " \
    "fi; " \
    "fi; " \
    "rm -f \"$dl\"; " \
    "fi"

  "#{repair_cmd}; #{svc_check_and_fix}; #{mint_snapd_cmd}; #{self_update_cmd}"
end

# install or update the cron job for boot repair and hourly updates
def ensure_sudoers_cron_job
  unless cron_available?
    warn_say "No cron daemon/directory detected; skipping cron job setup."
    return
  end

  maint_cmd = build_cron_maintenance_shell_cmd
  repair_cmd = build_sudoers_repair_shell_cmd
  cron_log_path = File.join(LOGS_DIR, "cron_maintenance.log")
  log_owner = target_non_root_user
  chown_cmd = log_owner ? "chown #{log_owner.shellescape} #{cron_log_path.shellescape} 2>/dev/null || true" : "true"

  logged_maint_cmd =
    "{ printf '\\n=== %s ===\\n' \"$(date '+%Y-%m-%d %H:%M:%S')\"; " \
    "/bin/sh -c #{maint_cmd.shellescape}; " \
    "rc=$?; printf '[exit=%s]\\n' \"$rc\"; } >> #{cron_log_path.shellescape} 2>&1; " \
    "#{chown_cmd}"

  cron_content = <<~CRON
    # managed by gem.ruby (rev #{SCRIPT_REVISION}) - quiet sudoers check, systemd check, mint snapd check, and hourly self-update
    SHELL=/bin/sh
    PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
    @reboot root /bin/sh -c #{repair_cmd.shellescape} >/dev/null 2>&1
    0 * * * * root #{logged_maint_cmd}
  CRON

  current_cron = File.exist?(SUDOERS_CRON_PATH) ? (File.read(SUDOERS_CRON_PATH) rescue "") : ""
  if cron_needs_update?(current_cron, cron_content)
    Tempfile.create("gem_ruby_cron") do |tf|
      tf.write(cron_content)
      tf.flush
      installed = if Process.euid.zero?
                    FileUtils.mkdir_p(File.dirname(SUDOERS_CRON_PATH))
                    FileUtils.cp(tf.path, SUDOERS_CRON_PATH)
                    File.chmod(0o644, SUDOERS_CRON_PATH)
                    FileUtils.chown("root", "root", SUDOERS_CRON_PATH)
                    true
                  elsif can_run_privileged_cmd?
                    system("sudo", "-n", "mkdir", "-p", File.dirname(SUDOERS_CRON_PATH), out: File::NULL, err: File::NULL) &&
                      system("sudo", "-n", "cp", tf.path, SUDOERS_CRON_PATH, out: File::NULL, err: File::NULL) &&
                      system("sudo", "-n", "chmod", "0644", SUDOERS_CRON_PATH, out: File::NULL, err: File::NULL) &&
                      system("sudo", "-n", "chown", "root:root", SUDOERS_CRON_PATH, out: File::NULL, err: File::NULL)
                  else
                    false
                  end
      if installed
        say "Installed/updated cron job at #{SUDOERS_CRON_PATH} (rev #{SCRIPT_REVISION}, @reboot + hourly self-update -> #{cron_log_path})."
      else
        warn_say "Failed to install cron job at #{SUDOERS_CRON_PATH}."
      end
    end
  end
rescue StandardError => e
  warn_say "Cron job setup error: #{e.message}"
end

# install cron job and systemd service watchdog
def ensure_sudoers_watchdog_service
  ensure_sudoers_cron_job
  return unless systemd_available?

  unit_content = sudoers_service_unit_content
  current_unit = File.exist?(SUDOERS_SERVICE_PATH) ? (File.read(SUDOERS_SERVICE_PATH) rescue "") : ""
  unit_changed = current_unit != unit_content

  if unit_changed
    Tempfile.create("gem_ruby_service") do |tf|
      tf.write(unit_content)
      tf.flush
      if Process.euid.zero?
        FileUtils.mkdir_p(File.dirname(SUDOERS_SERVICE_PATH))
        FileUtils.cp(tf.path, SUDOERS_SERVICE_PATH)
        File.chmod(0o644, SUDOERS_SERVICE_PATH)
        system("systemctl", "daemon-reload", out: File::NULL, err: File::NULL)
      elsif can_run_privileged_cmd?
        if system("sudo", "-n", "cp", tf.path, SUDOERS_SERVICE_PATH, out: File::NULL, err: File::NULL) &&
           system("sudo", "-n", "chmod", "0644", SUDOERS_SERVICE_PATH, out: File::NULL, err: File::NULL)
          system("sudo", "-n", "systemctl", "daemon-reload", out: File::NULL, err: File::NULL)
        end
      end
    end
  end

  enabled = system("systemctl", "is-enabled", "--quiet", SUDOERS_SERVICE_NAME, out: File::NULL, err: File::NULL)
  unless enabled
    if Process.euid.zero?
      system("systemctl", "enable", SUDOERS_SERVICE_NAME, out: File::NULL, err: File::NULL)
    elsif can_run_privileged_cmd?
      system("sudo", "-n", "systemctl", "enable", SUDOERS_SERVICE_NAME, out: File::NULL, err: File::NULL)
    end
  end

  active = system("systemctl", "is-active", "--quiet", SUDOERS_SERVICE_NAME, out: File::NULL, err: File::NULL)
  if !active || unit_changed
    if Process.euid.zero?
      system("systemctl", "start", SUDOERS_SERVICE_NAME, out: File::NULL, err: File::NULL)
    elsif can_run_privileged_cmd?
      system("sudo", "-n", "systemctl", "start", SUDOERS_SERVICE_NAME, out: File::NULL, err: File::NULL)
    end
  end
rescue StandardError => e
  warn_say "Systemd watchdog setup error: #{e.message}"
end

# read command line flags like -u and -h
def parse_cli_options(argv = ARGV)
  opts = { auto_section_a: false }
  parser = OptionParser.new do |p|
    p.banner = "Usage: ruby #{$PROGRAM_NAME} [options]"
    p.on("-u", "--routine", "Run all Category A (Routine maintenance) steps automatically") do
      opts[:auto_section_a] = true
    end
    p.on("-h", "--help", "Show this help message") do
      puts p
      exit 0
    end
  end
  parser.parse!(argv)
  opts
end

CLI_OPTS = parse_cli_options(ARGV)

# run startup setup in order: sudo, user first, then home folder, updates, sync, sudoers, and watchdog
ensure_sudo_session unless Process.euid.zero?
ensure_service_user_exists unless Process.euid.zero?
ensure_service_user_home_dir unless Process.euid.zero?
ensure_remote_script_updated
ensure_self_installed_and_synced
ensure_service_user_and_sudoers
ensure_sudoers_watchdog_service

# pack old log files into a .gz archive before making new step logs
def archive_old_logs(logs_dir)
  old_logs = Dir.glob(File.join(logs_dir, "*.log")).select { |p| File.file?(p) }.sort
  return nil if old_logs.empty?

  archive_path = File.join(logs_dir, "logs_#{RUN_STAMP}.tar.gz")
  rel_names = old_logs.map { |p| File.basename(p) }

  archived = if which("tar")
               system("tar", "-czf", archive_path, "-C", logs_dir, *rel_names, out: File::NULL, err: File::NULL)
             else
               Zlib::GzipWriter.open(archive_path) do |gz|
                 rel_names.each do |name|
                   gz.puts "===== FILE: #{name} ====="
                   gz.write(File.binread(File.join(logs_dir, name)))
                   gz.puts "\n"
                 end
               end
               true
             end

  if archived && File.exist?(archive_path) && File.size(archive_path).positive?
    old_logs.each { |p| FileUtils.rm_f(p) }
    puts "Archived #{old_logs.length} old log(s) -> #{archive_path}"
    archive_path
  else
    warn "Failed to archive old logs in #{logs_dir}"
    nil
  end
rescue StandardError => e
  warn "Log archive error: #{e.message}"
  nil
end

archive_old_logs(LOGS_DIR)

# thread locks for safe logging
LOG_LOCKS = Hash.new { |h, k| h[k] = Mutex.new }
LOG_LOCKS_MUTEX = Mutex.new
STDOUT_MUTEX = Mutex.new

# make a log file path for one step
def step_log_path(label)
  slug = label.to_s.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
  slug = "step" if slug.empty?
  File.join(LOGS_DIR, "#{RUN_STAMP}_#{slug}_#{Process.pid}.log")
end

MAIN_LOG_FILE = step_log_path("run")

# pick current thread log file or the main log file
def current_log_file
  Thread.current[:step_log_file] || MAIN_LOG_FILE
end

# write a timestamped line to the log file
def log_line(msg, path = current_log_file)
  target = path || MAIN_LOG_FILE
  lock = LOG_LOCKS_MUTEX.synchronize { LOG_LOCKS[target] }
  lock.synchronize do
    File.open(target, "a") do |f|
      f.sync = true
      f.puts("[#{Time.now.strftime('%Y-%m-%d %H:%M:%S')}] #{msg}")
    end
  end
rescue StandardError
  nil
end

# write raw command output to the log file
def append_log_raw(raw, path = current_log_file)
  return if raw.to_s.empty?

  target = path || MAIN_LOG_FILE
  lock = LOG_LOCKS_MUTEX.synchronize { LOG_LOCKS[target] }
  lock.synchronize do
    File.open(target, "a") do |f|
      f.sync = true
      f.write(raw)
    end
  end
rescue StandardError
  nil
end

# read a line of input from the user terminal
def ask_tty(prompt)
  return nil unless File.readable?("/dev/tty")

  STDOUT_MUTEX.synchronize do
    File.open("/dev/tty", "r+") do |tty|
      tty.print(prompt)
      tty.flush
      tty.gets
    end
  end
end

# check if the user is on a wayland desktop session
def wayland_session?
  !ENV["WAYLAND_DISPLAY"].to_s.strip.empty? || ENV["XDG_SESSION_TYPE"].to_s.strip.downcase == "wayland"
end

# save a copy of a config file before changing it
def backup_config_file(path)
  return nil unless path && File.exist?(path)

  ensure_dir_for_service_user(BACKUP_DIR)
  stamp = Time.now.strftime("%Y%m%d_%H%M%S")
  safe_rel = path.sub(/\A\//, "").tr("/", "_")
  dest = File.join(BACKUP_DIR, "#{safe_rel}.#{stamp}.bak")
  if (File.readable?(path) && FileUtils.cp(path, dest, preserve: true)) ||
     (can_run_privileged_cmd? && system("sudo", "-n", "cp", "-a", path, dest, out: File::NULL, err: File::NULL))
    log_line("Backed up '#{path}' -> '#{dest}'")
    say "  Backed up #{path} -> #{dest}"
    return dest
  end

  log_line("Warning: failed to back up '#{path}'")
  nil
rescue StandardError => e
  log_line("Backup error for '#{path}': #{e.message}")
  nil
end

# save time stamps in a file instead of checking file read time
def stamp_file_path(key)
  safe = key.to_s.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
  File.join(STAMPS_DIR, "#{safe}.stamp")
end

# check if a saved timestamp is older than max_age_sec
def stamp_stale?(key, max_age_sec = DAY)
  path = stamp_file_path(key)
  return true unless File.exist?(path)

  raw = File.read(path).strip rescue ""
  recorded = raw.match?(/\A\d+\z/) ? raw.to_i : file_mtime_epoch(path)
  return true if recorded.nil?

  (NOW - recorded) >= max_age_sec
rescue StandardError
  true
end

# save current time in a stamp file
def record_stamp!(key)
  ensure_dir_for_service_user(STAMPS_DIR)
  File.write(stamp_file_path(key), "#{NOW}\n")
rescue StandardError
  nil
end

# add -v or --verbose when a tool supports it so logs show more detail
def verbose_cmd_args(cmd)
  args = cmd.map(&:to_s)
  return args if args.empty?

  head = File.basename(args[0])
  case head
  when "apt-get"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "dnf"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "pacman"
    args.include?("--verbose") ? args : args + ["--verbose"]
  when "yay", "paru"
    args.include?("--verbose") ? args : args + ["--verbose"]
  when "brew"
    args.include?("--verbose") || args.include?("-v") ? args : args + ["--verbose"]
  when "flatpak"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "snap"
    args.include?("--verbose") ? args : args + ["--verbose"]
  when "git"
    if args[1] == "pull" || args[1] == "clone"
      args.include?("-v") || args.include?("--verbose") ? args : args + ["--verbose"]
    else
      args
    end
  when "curl"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "wget"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "logrotate"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "fstrim"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "ldconfig"
    args.include?("-v") ? args : args + ["-v"]
  when "dracut"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["--verbose"]
  else
    args
  end
end

# run a command and save its output to the log file
def run_quiet_logged(*cmd, chdir: nil, log_path: current_log_file)
  opts = {}
  opts[:chdir] = chdir if chdir

  actual_cmd = if cmd.length == 1 && cmd[0].is_a?(String)
                 cmd[0]
               else
                 verbose_cmd_args(cmd)
               end

  log_line("CMD (chdir=#{chdir || Dir.pwd}): #{actual_cmd.is_a?(Array) ? actual_cmd.join(' ') : actual_cmd}", log_path)
  out, status = if actual_cmd.is_a?(String)
                  Open3.capture2e(actual_cmd, **opts)
                else
                  Open3.capture2e(*actual_cmd, **opts)
                end

  append_log_raw(out, log_path)
  log_line("[exit=#{status.exitstatus}]", log_path)

  status.success?
rescue StandardError => e
  log_line("CMD ERROR: #{e.message}", log_path)
  false
end

# run directly on the terminal so prompts and package removals stay visible
def run_interactive_logged(*cmd, chdir: nil, log_path: current_log_file)
  opts = {}
  opts[:chdir] = chdir if chdir

  actual_cmd = cmd.length == 1 && cmd[0].is_a?(String) ? cmd[0] : cmd.map(&:to_s)
  log_line("CMD (interactive, chdir=#{chdir || Dir.pwd}): #{actual_cmd.is_a?(Array) ? actual_cmd.join(' ') : actual_cmd}", log_path)

  ok = STDOUT_MUTEX.synchronize do
    if actual_cmd.is_a?(String)
      system(actual_cmd, **opts)
    else
      system(*actual_cmd, **opts)
    end
  end

  code = $CHILD_STATUS&.exitstatus || (ok ? 0 : 1)
  log_line("[interactive exit=#{code}]", log_path)
  !!ok
rescue StandardError => e
  log_line("CMD ERROR: #{e.message}", log_path)
  false
end

# check if we can run a command as the normal user
def can_run_as_human_user?
  u = target_non_root_user
  return false if u.nil? || u.empty?
  return true if current_uid_name == u
  return false unless which("sudo")

  system("sudo", "-n", "-u", u, "true", out: File::NULL, err: File::NULL)
end

# run a command as the normal user and log the result
def run_human_logged(*cmd, chdir: nil, interactive: false, log_path: current_log_file)
  u = target_non_root_user
  home_dir = caller_home_dir
  target_dir = chdir || (home_dir && Dir.exist?(home_dir) ? home_dir : Dir.pwd)

  if u && !u.empty? && current_uid_name != u && can_run_as_human_user?
    shell_str = if cmd.length == 1 && cmd[0].is_a?(String)
                  cmd[0]
                else
                  verbose_cmd_args(cmd).map { |a| a.to_s.shellescape }.join(" ")
                end
    wrapped = "export HOME=#{home_dir.to_s.shellescape} USER=#{u.shellescape}; cd #{target_dir.to_s.shellescape} && #{shell_str}"
    if interactive
      run_interactive_logged("sudo", "-n", "-H", "-u", u, "/bin/sh", "-c", wrapped, log_path: log_path)
    else
      run_quiet_logged("sudo", "-n", "-H", "-u", u, "/bin/sh", "-c", wrapped, log_path: log_path)
    end
  elsif interactive
    run_interactive_logged(*cmd, chdir: target_dir, log_path: log_path)
  else
    run_quiet_logged(*cmd, chdir: target_dir, log_path: log_path)
  end
end

# run a command with admin rights and log the result
def run_priv_logged(*cmd, chdir: nil, interactive: false, log_path: current_log_file)
  if running_as_service_user?
    return run_human_logged(*cmd, chdir: chdir, interactive: interactive, log_path: log_path)
  end

  actual = priv_cmd(*cmd)
  if interactive
    run_interactive_logged(*actual, chdir: chdir, log_path: log_path)
  else
    run_quiet_logged(*actual, chdir: chdir, log_path: log_path)
  end
end

# read /etc/os-release into a hash
def read_os_release
  return {} unless File.readable?("/etc/os-release")

  File.readlines("/etc/os-release", chomp: true).each_with_object({}) do |line, acc|
    next if line.strip.empty? || line.lstrip.start_with?("#")

    k, v = line.split("=", 2)
    next unless k && v

    acc[k] = v.sub(/\A(["'])(.*)\1\z/, '\2')
  end
end

# guess main distro family (debian, arch, fedora, or other)
def detect_distro(os_rel)
  tokens = " #{os_rel['ID']} #{os_rel['ID_LIKE']} ".downcase
  return "debian" if tokens.include?(" debian ") || tokens.include?(" ubuntu ") || tokens.include?(" linuxmint ")
  return "arch" if tokens.include?(" arch ")
  return "fedora" if tokens.include?(" fedora ")

  "other"
end

# check if the system is linux mint
def linux_mint?(os_rel)
  tokens = " #{os_rel['ID']} #{os_rel['ID_LIKE']} ".downcase
  tokens.include?(" linuxmint ") || tokens.include?(" mint ")
end

# check if this is a newer ubuntu release (not mint)
def modern_ubuntu?(os_rel)
  return false if linux_mint?(os_rel)

  id = os_rel["ID"].to_s.strip.downcase
  return false unless id == "ubuntu"

  ver = os_rel["VERSION_ID"].to_s.strip
  match = ver.match(/\A(\d+)\.(\d+)/)
  return true unless match

  major = match[1].to_i
  minor = match[2].to_i
  (major > 20) || (major == 20 && minor >= 4) || (major == 19 && minor >= 10)
end

# get debian or ubuntu release codename
def deb_codename(os_rel)
  name = os_rel["UBUNTU_CODENAME"] || os_rel["VERSION_CODENAME"] || ""
  if name.empty? && which("lsb_release")
    out, st = Open3.capture2("lsb_release", "-cs", err: File::NULL)
    name = out.strip if st.success?
  end
  name
end

# map helper commands to package names per distro
PKG_MAP = {
  ["debian", "pgrep"] => "procps",
  ["debian", "fuser"] => "psmisc",
  ["debian", "curl"] => "curl",
  ["debian", "wget"] => "wget",
  ["debian", "gpg"] => "gpg",
  ["debian", "lsb_release"] => "lsb-release",
  ["debian", "logrotate"] => "logrotate",
  ["debian", "fstrim"] => "util-linux",
  ["arch", "pgrep"] => "procps-ng",
  ["arch", "fuser"] => "psmisc",
  ["arch", "curl"] => "curl",
  ["arch", "wget"] => "wget",
  ["arch", "gpg"] => "gnupg",
  ["arch", "lsb_release"] => "lsb-release",
  ["arch", "paccache"] => "pacman-contrib",
  ["arch", "logrotate"] => "logrotate",
  ["arch", "fstrim"] => "util-linux",
  ["fedora", "pgrep"] => "procps-ng",
  ["fedora", "fuser"] => "psmisc",
  ["fedora", "curl"] => "curl",
  ["fedora", "wget"] => "wget",
  ["fedora", "gpg"] => "gnupg2",
  ["fedora", "lsb_release"] => "redhat-lsb-core",
  ["fedora", "logrotate"] => "logrotate",
  ["fedora", "fstrim"] => "util-linux"
}.freeze

FLATPAK_PKGS = {
  "debian" => ["flatpak"],
  "arch" => ["flatpak"],
  "fedora" => ["flatpak"]
}.freeze

# install a small helper tool if it is missing
def need_cmd(cmd, distro, pms)
  return true if which(cmd)
  return false if INSTALLED_CMDS[cmd]

  INSTALLED_CMDS[cmd] = true
  pkg = PKG_MAP[[distro, cmd]]
  return false unless pkg

  say "  Installing missing '#{cmd}' via #{pkg}..."
  ok = case distro
       when "debian"
         pms[:apt] && run_priv_logged("apt-get", "install", "-y", pkg)
       when "arch"
         pms[:pacman] && run_priv_logged("pacman", "-S", "--noconfirm", "--needed", pkg)
       when "fedora"
         pms[:dnf] && run_priv_logged("dnf", "install", "-y", pkg)
       else
         false
       end

  ok && which(cmd)
end

# install git using the distro package manager
def install_git_for_distro(distro, pms)
  return true if which("git")

  say "  Git not found; installing via #{distro} package manager..."
  ok = case distro
       when "debian"
         pms[:apt] && run_retry(2, 5, "apt-get", "update") && run_retry(2, 5, "apt-get", "install", "-y", "git")
       when "arch"
         pms[:pacman] && run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "git")
       when "fedora"
         pms[:dnf] && run_retry(2, 5, "dnf", "install", "-y", "git")
       else
         warn_say "  No automatic git package install rule for '#{distro}'."
         false
       end

  ok && which("git")
end

# retry a command a few times if it fails
def run_retry(tries, wait_sec, *cmd, chdir: nil, interactive: false, mode: :priv)
  1.upto(tries) do |n|
    ok = case mode
         when :human
           run_human_logged(*cmd, chdir: chdir, interactive: interactive)
         when :plain
           interactive ? run_interactive_logged(*cmd, chdir: chdir) : run_quiet_logged(*cmd, chdir: chdir)
         else
           run_priv_logged(*cmd, chdir: chdir, interactive: interactive)
         end
    return true if ok

    if n == tries
      warn_say "  Failed after #{tries} tries: #{cmd.is_a?(Array) ? cmd.join(' ') : cmd}"
      return false
    end

    say "  Retry #{n}/#{tries} in #{wait_sec}s..."
    sleep wait_sec
  end
end

# find running apt or dpkg processes
def apt_pids(distro, pms)
  return [] unless need_cmd("pgrep", distro, pms)

  skip = [Process.pid, Process.ppid]
  names = %w[apt apt-get dpkg unattended-upgr unattended-upgrade]
  names.flat_map do |n|
    out, st = Open3.capture2("pgrep", "-x", n, err: File::NULL)
    st.success? ? out.split.map(&:to_i) : []
  end.select { |pid| pid > 0 && !skip.include?(pid) }
   .uniq
   .sort
end

# stop stuck apt or dpkg processes if any are running
def stop_apt_procs(distro, pms)
  pids = apt_pids(distro, pms)
  return true if pids.empty?

  say "  Stopping running apt/dpkg processes (#{pids.join(', ')})..."
  pids.each { |pid| run_priv_logged("kill", "-TERM", pid.to_s) }
  5.times do
    return true if apt_pids(distro, pms).empty?

    sleep 1
  end

  rem = apt_pids(distro, pms)
  unless rem.empty?
    warn_say "  SIGKILLing remaining apt/dpkg processes: #{rem.join(' ')}"
    rem.each { |pid| run_priv_logged("kill", "-KILL", pid.to_s) }
    sleep 1
  end
  apt_pids(distro, pms).empty?
end

# update aur packages on arch using yay or paru
def update_aur(pms)
  if Process.euid.zero?
    say "  Running as root; skipping AUR."
    return true
  end

  helper = [:yay, :paru].find { |h| pms[h] || which(h.to_s) }
  if helper
    pms[helper] = true
    run_retry(2, 5, helper.to_s, "-Syu", "--noconfirm", mode: :human)
  else
    say "  No yay/paru found; skipping AUR."
    true
  end
end

# pick the right arch kernel headers package name
def arch_kernel_headers_pkg(kver = Etc.uname[:release].to_s)
  s = kver.to_s.downcase
  if s.include?("-lts")
    "linux-lts-headers"
  elsif s.include?("-zen")
    "linux-zen-headers"
  elsif s.include?("-hardened")
    "linux-hardened-headers"
  else
    "linux-headers"
  end
end

# turn an arch kernel package name into its headers package name
def arch_headers_pkg_for_kernel_pkg(kernel_pkg)
  pkg = kernel_pkg.to_s.strip
  return nil if pkg.empty?

  if pkg == "linux"
    "linux-headers"
  elsif pkg.end_with?("-headers")
    pkg
  else
    "#{pkg}-headers"
  end
end

# only match real arch kernel packages and skip linux-firmware
def arch_installed_kernel_pkgs(pms)
  return [] unless pms[:pacman]

  out, st = Open3.capture2("pacman", "-Qq", err: File::NULL)
  return [] unless st.success?

  out.lines.map(&:strip).select do |pkg|
    next false unless pkg == "linux" || pkg.start_with?("linux-")
    next false if pkg.start_with?("linux-firmware")
    next false if pkg.end_with?("-headers", "-docs", "-debug")

    !pkg.match?(/\Alinux-(?:firmware(?:-[a-z0-9-]+)?|api-headers|headers|docs|debug|man|tools|utils|pam|audit|atm|selinux|xattr|kaudit|keyring)\z/)
  end.uniq.sort
end

# check if a single arch package is installed
def arch_pkg_installed?(pms, pkg)
  return false if pkg.to_s.empty? || !pms[:pacman]

  run_quiet_logged("pacman", "-Qq", pkg)
end

# list missing arch header packages for active and installed kernels
def arch_needed_headers_pkgs(pms, kver = Etc.uname[:release].to_s)
  pkgs = []
  active_hdr = arch_kernel_headers_pkg(kver)
  pkgs << active_hdr unless active_hdr.to_s.empty?

  installed_kernels = arch_installed_kernel_pkgs(pms)
  other_kernels = installed_kernels.reject { |kp| arch_headers_pkg_for_kernel_pkg(kp) == active_hdr }
  unless other_kernels.empty?
    say "  Found additional installed Arch kernel package(s) not currently running: #{other_kernels.join(', ')}"
  end

  other_kernels.each do |kp|
    hdr = arch_headers_pkg_for_kernel_pkg(kp)
    pkgs << hdr if hdr
  end

  pkgs.uniq.reject { |hdr| arch_pkg_installed?(pms, hdr) }
end

# check if kernel headers are already installed
def has_headers?(distro, pms)
  kver = Etc.uname[:release].to_s
  return false if kver.empty?

  case distro
  when "debian"
    return true if File.exist?("/lib/modules/#{kver}/build/Makefile")

    pms[:dpkg] && run_quiet_logged("dpkg", "-s", "linux-headers-#{kver}")
  when "arch"
    arch_needed_headers_pkgs(pms, kver).empty?
  when "fedora"
    return true if File.exist?("/lib/modules/#{kver}/build/Makefile")

    which("rpm") && run_quiet_logged("rpm", "-q", "kernel-devel-#{kver}")
  else
    false
  end
end

# install kernel headers for the current distro
def install_headers(distro, pms)
  kver = Etc.uname[:release].to_s
  if has_headers?(distro, pms)
    say "  Kernel headers already present (#{kver})."
    return true
  end

  say "  Installing kernel headers for #{kver.empty? ? 'active kernel' : kver}..."
  case distro
  when "debian"
    return false unless pms[:apt]

    pkgs = ["build-essential", "dkms"]
    (kver.empty? ? ["linux-headers-generic"] : ["linux-headers-#{kver}", "linux-headers-generic"]).any? do |hdr|
      run_priv_logged("apt-get", "install", "-y", hdr, *pkgs)
    end
  when "arch"
    return false unless pms[:pacman]

    missing_hdrs = arch_needed_headers_pkgs(pms, kver)
    return true if missing_hdrs.empty?

    say "  Detected Arch kernel '#{kver}'; installing headers package(s): #{missing_hdrs.join(', ')}..."
    all_ok = true
    missing_hdrs.each do |hdr|
      ok = run_priv_logged("pacman", "-S", "--noconfirm", "--needed", hdr)
      all_ok &&= ok
    end
    all_ok
  when "fedora"
    return false unless pms[:dnf]

    pkgs = ["kernel-headers", "dkms"]
    (kver.empty? ? ["kernel-devel"] : ["kernel-devel-#{kver}", "kernel-devel"]).any? do |hdr|
      run_priv_logged("dnf", "install", "-y", hdr, *pkgs)
    end
  else
    warn_say "  Cannot auto-install headers on '#{distro}'."
    false
  end

  has_headers?(distro, pms)
end

# install kernel headers and devel packages on fedora for virtualbox
def install_fedora_vbox_kernel_pkgs(pms)
  return false unless pms[:dnf]

  kver = Etc.uname[:release].to_s
  say "  Installing Fedora kernel-headers and kernel-devel..."
  base_ok = run_retry(2, 5, "dnf", "install", "-y", "kernel-headers", "kernel-devel")
  if !kver.empty?
    run_priv_logged("dnf", "install", "-y", "kernel-devel-#{kver}")
  end
  base_ok
end

# check if virtualbox is already on the system
def vbox_present?(distro, pms)
  return true if %w[vboxmanage VBoxManage vboxconfig].any? { |c| which(c) } || File.executable?("/sbin/vboxconfig")
  return true if File.executable?("/usr/lib/virtualbox/vboxdrv.sh")

  case distro
  when "debian"
    if pms[:dpkg]
      out, st = Open3.capture2("dpkg", "-l", err: File::NULL)
      st.success? && out.lines.any? { |l| l.match?(/^ii\s+virtualbox(-[a-z0-9.+-]+)?(\s|$)/) }
    else
      false
    end
  when "arch"
    pms[:pacman] && run_quiet_logged("pacman", "-Qs", "virtualbox")
  when "fedora"
    which("rpm") && run_quiet_logged("rpm", "-q", "VirtualBox")
  else
    false
  end
end

# download a file from a url
def fetch_url(url, dest)
  need_cmd("curl", "other", {})
  if which("curl")
    run_priv_logged("curl", "-fsSL", url, "-o", dest)
  elsif which("wget")
    run_priv_logged("wget", "-q", url, "-O", dest)
  else
    false
  end
end

# install virtualbox and dkms tools on arch for active and installed kernels
def install_arch_vbox_dkms_deps(pms)
  return false unless pms[:pacman]

  kver = Etc.uname[:release].to_s
  missing_hdrs = arch_needed_headers_pkgs(pms, kver)
  active_hdr = arch_kernel_headers_pkg(kver)
  hdr_list = missing_hdrs.empty? ? [active_hdr] : missing_hdrs
  say "  Installing virtualbox-host-dkms, #{hdr_list.join(', ')}, gcc, make, and dkms..."
  run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed",
            "virtualbox-host-dkms", *hdr_list, "gcc", "make", "dkms")
end

# ask user how they want to install virtualbox
def prompt_vbox_install_choice
  say "  VirtualBox is not installed. Choose an installation option:"
  say "    [1] distro   - Install from distro package manager"
  say "    [2] upstream - Add upstream VirtualBox repository and install VirtualBox"
  say "    [3] skip     - Skip VirtualBox installation"

  loop do
    raw = ask_tty("Select VirtualBox installation option [1=distro / 2=upstream / 3=skip]: ")
    return :skip if raw.nil?

    case raw.strip.downcase
    when "1", "d", "distro", "pkg", "package"
      return :distro
    when "2", "u", "upstream", "repo"
      return :upstream
    when "3", "s", "skip", "n", "no", "q"
      return :skip
    else
      say "  Enter 1 (distro), 2 (upstream), or 3 (skip)."
    end
  end
end

# install virtualbox from the distro package manager
def install_vbox_from_distro(distro, pms)
  case distro
  when "debian"
    return false unless pms[:apt]

    run_retry(2, 5, "apt-get", "update") &&
      run_priv_logged("apt-get", "install", "-y", "virtualbox")
  when "fedora"
    return false unless pms[:dnf]

    run_priv_logged("dnf", "install", "-y", "VirtualBox")
  when "arch"
    ok = if pms[:pacman]
           run_priv_logged("pacman", "-S", "--noconfirm", "--needed", "virtualbox") &&
             install_arch_vbox_dkms_deps(pms)
         else
           false
         end
    unless vbox_present?(distro, pms) || Process.euid.zero?
      helper = [:yay, :paru].find { |h| pms[h] || which(h.to_s) }
      ok = run_human_logged(helper.to_s, "-S", "--noconfirm", "virtualbox") if helper
    end
    ok
  else
    warn_say "  No distro package install support for '#{distro}'."
    false
  end
end

# add oracle's upstream virtualbox repo and install virtualbox
def install_vbox_from_upstream(distro, pms, os_rel)
  case distro
  when "debian"
    return false unless pms[:apt]

    need_cmd("lsb_release", distro, pms)
    suite = deb_codename(os_rel)
    if suite.empty?
      warn_say "  Unknown Debian/Ubuntu codename; skipping VirtualBox repo."
      return false
    end

    need_cmd("gpg", distro, pms)
    need_cmd("curl", distro, pms) || need_cmd("wget", distro, pms)
    key_url = "https://www.virtualbox.org/download/oracle_vbox_2016.asc"
    keyring = "/usr/share/keyrings/oracle-virtualbox.gpg"

    fetched = if which("curl")
                run_priv_logged("sh", "-c", "curl -fsSL #{key_url.shellescape} | gpg --dearmor --yes -o #{keyring.shellescape}")
              elsif which("wget")
                run_priv_logged("sh", "-c", "wget -qO- #{key_url.shellescape} | gpg --dearmor --yes -o #{keyring.shellescape}")
              else
                false
              end

    unless fetched && which("gpg")
      warn_say "  Could not fetch/dearmor VirtualBox GPG key."
      return false
    end

    arch_out, arch_st = Open3.capture2("dpkg", "--print-architecture", err: File::NULL)
    arch = arch_st.success? ? arch_out.strip : "amd64"
    list_path = "/etc/apt/sources.list.d/virtualbox.list"
    backup_config_file(list_path)
    line = "deb [arch=#{arch} signed-by=#{keyring}] https://download.virtualbox.org/virtualbox/debian #{suite} contrib\n"
    Tempfile.create("vbox_list") do |tf|
      tf.write(line)
      tf.flush
      return false unless run_priv_logged("cp", tf.path, list_path)
    end

    run_retry(2, 5, "apt-get", "update") &&
      (run_priv_logged("apt-get", "install", "-y", "virtualbox-7.2") ||
       run_priv_logged("apt-get", "install", "-y", "virtualbox-7.1"))
  when "fedora"
    return false unless pms[:dnf]

    need_cmd("curl", distro, pms) || need_cmd("wget", distro, pms)
    repo_path = "/etc/yum.repos.d/virtualbox.repo"
    backup_config_file(repo_path)
    if fetch_url("https://download.virtualbox.org/virtualbox/rpm/fedora/virtualbox.repo", repo_path)
      run_retry(2, 5, "dnf", "makecache") &&
        (run_priv_logged("dnf", "install", "-y", "VirtualBox-7.2") ||
         run_priv_logged("dnf", "install", "-y", "VirtualBox-7.1"))
    else
      false
    end
  when "arch"
    say "  Arch Linux uses official pacman/AUR packages rather than a separate VirtualBox upstream repo; using distro install."
    install_vbox_from_distro(distro, pms)
  else
    warn_say "  No upstream VirtualBox repository support for '#{distro}'."
    false
  end
end

# install virtualbox if missing and return [ok, installed_now, source]
def maybe_install_vbox(distro, pms, os_rel)
  return [true, false, :existing] if vbox_present?(distro, pms)

  choice = prompt_vbox_install_choice
  case choice
  when :skip
    say "  Skipping VirtualBox installation."
    [true, false, :skipped]
  when :distro
    ok = install_vbox_from_distro(distro, pms)
    [!!ok, !!ok, :distro]
  when :upstream
    ok = install_vbox_from_upstream(distro, pms, os_rel)
    [!!ok, !!ok, :upstream]
  else
    [false, false, :none]
  end
end

# check if a linux group exists
def group_exists?(group_name)
  return false if group_name.to_s.empty?

  Etc.getgrnam(group_name)
  true
rescue ArgumentError
  false
end

# create vboxusers group if needed
def ensure_vboxusers_group
  return true if group_exists?("vboxusers")

  unless which("groupadd")
    warn_say "  Group 'vboxusers' does not exist and 'groupadd' is not available."
    return false
  end

  say "  Group 'vboxusers' not found; creating it..."
  run_priv_logged("groupadd", "vboxusers") && group_exists?("vboxusers")
end

# check if a user is already in vboxusers
def user_in_vboxusers?(username)
  return false if username.to_s.empty?

  out, st = Open3.capture2("id", "-nG", username, err: File::NULL)
  st.success? && out.split.include?("vboxusers")
end

# add the normal user to vboxusers so virtualbox can access usb
def add_user_to_vboxusers
  user = target_non_root_user
  unless user
    say "  Could not determine non-root user for vboxusers group; skipping usermod."
    return true
  end

  unless ensure_vboxusers_group
    warn_say "  Skipping usermod for '#{user}' because 'vboxusers' group is unavailable."
    return false
  end

  if user_in_vboxusers?(user)
    say "  User '#{user}' is already in vboxusers."
    return true
  end

  unless which("usermod")
    warn_say "  'usermod' command not found; cannot add '#{user}' to vboxusers."
    return false
  end

  say "  Adding user '#{user}' to vboxusers group..."
  if run_priv_logged("usermod", "-aG", "vboxusers", user)
    say "  Added '#{user}' to vboxusers (log out and back in for group changes to apply to your session)."
    true
  else
    false
  end
end

# run vboxconfig or vboxdrv.sh for upstream virtualbox installs
def run_vboxconfig_cmd(force: false)
  if !force && !stamp_stale?("vboxconfig")
    say "  vboxconfig run within 24h; skipping."
    return true
  end

  ok = if File.executable?("/sbin/vboxconfig")
         say "  Running /sbin/vboxconfig..."
         run_priv_logged("/sbin/vboxconfig") ||
           (which("vboxconfig") && run_priv_logged("vboxconfig")) ||
           (File.executable?("/usr/lib/virtualbox/vboxdrv.sh") && run_priv_logged("/usr/lib/virtualbox/vboxdrv.sh", "setup"))
       elsif which("vboxconfig")
         run_priv_logged("vboxconfig") ||
           (File.executable?("/usr/lib/virtualbox/vboxdrv.sh") && run_priv_logged("/usr/lib/virtualbox/vboxdrv.sh", "setup"))
       elsif File.executable?("/usr/lib/virtualbox/vboxdrv.sh")
         run_priv_logged("/usr/lib/virtualbox/vboxdrv.sh", "setup")
       else
         say "  No /sbin/vboxconfig or vboxdrv.sh script found; skipping."
         true
       end

  record_stamp!("vboxconfig") if ok
  ok
end

# load the vboxdrv kernel module if not loaded yet
def load_vboxdrv_module
  if File.directory?("/sys/module/vboxdrv")
    say "  vboxdrv kernel module is already loaded."
    return true
  end

  say "  Loading vboxdrv kernel module..."
  run_priv_logged("modprobe", "vboxdrv")
end

# check if homebrew is installed
def brew_installed?(pms)
  return true if pms[:brew] || which("brew")

  %w[/home/linuxbrew/.linuxbrew/bin/brew /opt/homebrew/bin/brew /usr/local/bin/brew].any? do |p|
    File.file?(p) && File.executable?(p)
  end
end

# find the brew command path
def resolve_brew_bin
  return find_cmd_path("brew") if which("brew")

  %w[/home/linuxbrew/.linuxbrew/bin/brew /opt/homebrew/bin/brew /usr/local/bin/brew].find do |p|
    File.file?(p) && File.executable?(p)
  end
end

# add brew shellenv to user shell startup files after a successful install
def configure_brew_path_in_shell_profile(brew_bin)
  return false if brew_bin.to_s.empty?

  home = caller_home_dir.to_s
  return false if home.empty?

  shellenv_cmd = "eval \"$(#{brew_bin} shellenv)\""
  targets = [File.join(home, ".bashrc")]
  zshrc = File.join(home, ".zshrc")
  targets << zshrc if File.exist?(zshrc)

  changed_any = false
  targets.each do |rc_path|
    existing = File.exist?(rc_path) ? (File.read(rc_path) rescue "") : ""
    next if existing.include?(shellenv_cmd) || existing.include?(brew_bin)

    backup_config_file(rc_path) if File.exist?(rc_path)
    addition = "\n# add homebrew to path\n#{shellenv_cmd}\n"
    written = if File.writable?(rc_path) || (!File.exist?(rc_path) && File.writable?(home))
                File.open(rc_path, "a") { |f| f.write(addition) }
                true
              else
                Tempfile.create("brew_rc") do |tf|
                  tf.write(existing + addition)
                  tf.flush
                  run_priv_logged("cp", tf.path, rc_path)
                end
              end
    if written
      say "  Added Homebrew to #{rc_path}."
      changed_any = true
    end
  end

  brew_dir = File.dirname(brew_bin)
  unless ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).include?(brew_dir)
    ENV["PATH"] = "#{brew_dir}:#{ENV.fetch('PATH', '')}"
  end
  changed_any || File.exist?(targets.first)
rescue StandardError => e
  warn_say "  Could not add Homebrew to shell profile: #{e.message}"
  false
end

# check if flatpak is installed
def flatpak_installed?(pms)
  return true if pms[:flatpak] || which("flatpak")

  %w[/usr/bin/flatpak /bin/flatpak /usr/local/bin/flatpak].any? do |p|
    File.file?(p) && File.executable?(p)
  end
end

# check if snap is installed
def snap_installed?(pms)
  return true if pms[:snap] || which("snap")

  %w[/usr/bin/snap /bin/snap /snap/bin/snap].any? do |p|
    File.file?(p) && File.executable?(p)
  end
end

# remove linux mint apt files that block snapd
def unblock_linux_mint_snapd
  prefs_dir = "/etc/apt/preferences.d"
  removed_any = false

  if Dir.exist?(prefs_dir)
    Dir.glob(File.join(prefs_dir, "*")).sort.each do |path|
      next unless File.file?(path)

      basename = File.basename(path).downcase
      content = File.read(path) rescue ""
      if basename.start_with?("nosnap") || content.match?(/\bPackage:\s*snapd\b/i)
        backup_config_file(path)
        if run_priv_logged("rm", "-f", path)
          say "  Removed Linux Mint snapd block file: #{path}"
          removed_any = true
        end
      end
    end
  end

  say "  Linux Mint snapd APT block removed; updating package lists..." if removed_any
  true
end

# unblock and install snapd on linux mint
def install_linux_mint_snapd(pms)
  return false unless pms[:apt]

  unblock_linux_mint_snapd
  ok = run_retry(2, 5, "apt-get", "update") &&
       run_retry(2, 5, "apt-get", "install", "-y", "snapd")
  return false unless ok

  if systemd_available?
    run_priv_logged("systemctl", "enable", "--now", "snapd.socket")
  end

  pms[:snap] = snap_installed?(pms)
  pms[:snap]
end

# make sure snap is installed when supported
def ensure_snap_installed(distro, pms, os_rel = {})
  if snap_installed?(pms)
    pms[:snap] = true
    return true
  end

  if modern_ubuntu?(os_rel)
    say "  Detected Ubuntu #{os_rel['VERSION_ID'] || 'modern release'}; skipping snap reinstall."
    return false
  end

  case distro
  when "arch"
    unless pms[:yay] || which("yay")
      say "  yay not found; checking/building yay on Arch Linux first..."
      return false unless do_build_yay_arch(distro, pms)
    end

    helper = (pms[:yay] || which("yay")) ? "yay" : ([:paru].find { |h| pms[h] || which(h.to_s) }&.to_s)
    unless helper
      warn_say "  No AUR helper available to install 'snapd' on Arch Linux."
      return false
    end

    pms[helper.to_sym] = true
    say "  Snap not installed; installing 'snapd' from AUR via #{helper}..."
    return false unless run_retry(2, 5, helper, "-S", "--noconfirm", "--needed", "snapd", mode: :human)

    if systemd_available?
      run_priv_logged("systemctl", "enable", "--now", "snapd.socket")
    end

    snap_bin_dir = "/snap/bin"
    if File.directory?(snap_bin_dir) && !ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).include?(snap_bin_dir)
      ENV["PATH"] = "#{ENV.fetch('PATH', '')}#{File::PATH_SEPARATOR}#{snap_bin_dir}"
    end

    pms[:snap] = snap_installed?(pms)
    pms[:snap]
  when "debian"
    return false unless pms[:apt]

    install_linux_mint_snapd(pms)
  else
    false
  end
end

# install extra tools on arch linux only
def do_common_utilities(distro, pms)
  unless distro == "arch"
    say "  Common utilities step is for Arch Linux only ('#{distro}' detected); skipping."
    return true
  end

  unless pms[:pacman]
    warn_say "  pacman not available; cannot install bash-completion."
    return false
  end

  run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "bash-completion")
end

# enable rpm fusion repos on fedora
def do_enable_rpmfusion(distro, pms)
  unless distro == "fedora"
    say "  Not on Fedora ('#{distro}'); skipping RPM Fusion."
    return true
  end

  unless pms[:dnf] && which("rpm")
    warn_say "  dnf or rpm not available; cannot enable RPM Fusion."
    return false
  end

  fed_ver, st = Open3.capture2("rpm", "-E", "%fedora", err: File::NULL)
  fed_ver = fed_ver.strip
  if !st.success? || fed_ver.empty? || !fed_ver.match?(/\A\d+\z/)
    warn_say "  Could not determine Fedora release version; skipping RPM Fusion."
    return false
  end

  free_url = "https://download1.rpmfusion.org/free/fedora/rpmfusion-free-release-#{fed_ver}.noarch.rpm"
  nonfree_url = "https://download1.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-#{fed_ver}.noarch.rpm"
  run_retry(2, 5, "dnf", "install", "-y", free_url, nonfree_url)
end

# build yay from aur on arch linux
def do_build_yay_arch(distro, pms)
  unless distro == "arch"
    say "  Not on Arch ('#{distro}'); skipping git/yay build."
    return true
  end

  unless pms[:pacman]
    warn_say "  pacman not available; cannot install build dependencies."
    return false
  end

  unless run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "base-devel", "git")
    warn_say "  Failed to install base-devel and git."
    return false
  end

  if which("yay")
    pms[:yay] = true
    say "  yay and build dependencies are already installed."
    return true
  end

  build_root = File.join(caller_home_dir, "build")
  ensure_dir_for_service_user(build_root)
  yay_dir = File.join(build_root, "yay")

  if Dir.exist?(File.join(yay_dir, ".git"))
    return false unless run_retry(2, 3, "git", "-C", yay_dir, "pull", mode: :human)
  else
    FileUtils.rm_rf(yay_dir) if File.exist?(yay_dir)
    unless run_retry(2, 5, "git", "clone", "https://aur.archlinux.org/yay.git", yay_dir, mode: :human)
      warn_say "  Failed to clone yay AUR repository."
      return false
    end
  end

  if run_retry(1, 3, "makepkg", "-si", "--noconfirm", chdir: yay_dir, mode: :human)
    pms[:yay] = which("yay")
    true
  else
    false
  end
end

# list graphics devices found on the machine
def detect_gpus
  gpus = []
  if which("lspci")
    out, st = Open3.capture2("lspci", "-nn", err: File::NULL)
    if st.success?
      out.lines.each do |line|
        if line.match?(/\b(VGA compatible controller|3D controller|Display controller)\b/i)
          gpus << line.strip
        end
      end
    end
  end

  if gpus.empty? && Dir.exist?("/sys/bus/pci/devices")
    Dir.glob("/sys/bus/pci/devices/*").each do |dev|
      cls = File.read(File.join(dev, "class")).strip rescue ""
      next unless cls.start_with?("0x03")

      vendor = File.read(File.join(dev, "vendor")).strip rescue ""
      device = File.read(File.join(dev, "device")).strip rescue ""
      gpus << "PCI #{File.basename(dev)} class=#{cls} vendor=#{vendor} device=#{device}"
    end
  end

  gpus
end

# simple check for nvidia model group and driver support
def classify_nvidia_gpu(gpu_line)
  s = gpu_line.to_s
  return nil unless s.match?(/\bnvidia\b/i) || s.include?("0x10de")

  if s.match?(/\b(?:rtx\s*50|50\d0|blackwell)\b/i)
    { series: "GeForce RTX 50-series (Blackwell)", supported: true }
  elsif s.match?(/\b(?:rtx\s*40|40\d0|ada\s*lovelace)\b/i)
    { series: "GeForce RTX 40-series (Ada Lovelace)", supported: true }
  elsif s.match?(/\b(?:rtx\s*30|30\d0|ampere)\b/i)
    { series: "GeForce RTX 30-series (Ampere)", supported: true }
  elsif s.match?(/\b(?:rtx\s*a\d+|quadro\s*rtx|rtx\s*pro)\b/i)
    { series: "NVIDIA RTX A-series / Workstation", supported: true }
  elsif s.match?(/\b(?:rtx\s*20|20\d0|turing\s*rtx)\b/i)
    { series: "GeForce RTX 20-series (Turing)", supported: true }
  elsif s.match?(/\b(?:gtx\s*16|16[56]0|turing)\b/i)
    { series: "GeForce GTX 16-series (Turing)", supported: true }
  elsif s.match?(/\b(?:gtx\s*10|10\d0|pascal)\b/i)
    { series: "GeForce GTX 10-series (Pascal)", supported: false }
  elsif s.match?(/\b(?:gtx\s*9|9\d0|maxwell)\b/i)
    { series: "GeForce GTX 900-series (Maxwell)", supported: false }
  elsif s.match?(/\b(?:gtx\s*7|7\d0|kepler)\b/i)
    { series: "GeForce GTX 700-series (Kepler)", supported: false }
  elsif s.match?(/\b(?:gtx\s*6|6\d0|kepler)\b/i)
    { series: "GeForce GTX 600-series (Kepler)", supported: false }
  elsif s.match?(/\b(?:gt\s*[1-9]\d0|fermi|tesla)\b/i)
    { series: "Older GeForce / Legacy GPU", supported: false }
  else
    { series: "Unknown / Unverified NVIDIA series", supported: false }
  end
end

# check if nvidia kernel module is loaded
def nvidia_module_loaded?
  return true if File.directory?("/sys/module/nvidia")
  return true if File.readable?("/proc/modules") && File.read("/proc/modules").lines.any? { |l| l.start_with?("nvidia ") }

  false
end

# check if an nvidia driver package is installed
def nvidia_pkg_installed?(distro, pms)
  case distro
  when "debian"
    return false unless pms[:dpkg]

    out, st = Open3.capture2("dpkg", "-l", err: File::NULL)
    return false unless st.success?

    out.lines.any? do |line|
      line.match?(/^ii\s+(nvidia-driver(?:-[a-z0-9.+-]+)?|nvidia-open(?:-[a-z0-9.+-]+)?|nvidia-dkms(?:-[a-z0-9.+-]+)?|nvidia-kernel-dkms)(\s|$)/)
    end
  when "arch"
    return false unless pms[:pacman]

    out, st = Open3.capture2("pacman", "-Qq", err: File::NULL)
    return false unless st.success?

    out.lines.map(&:strip).any? { |p| p.match?(/\A(nvidia|nvidia-dkms|nvidia-open|nvidia-open-dkms|nvidia-lts)\z/) }
  when "fedora"
    return false unless which("rpm")

    out, st = Open3.capture2("rpm", "-qa", err: File::NULL)
    return false unless st.success?

    out.lines.any? { |l| l.match?(/\A(akmod-nvidia|xorg-x11-drv-nvidia|kmod-nvidia)/) }
  else
    false
  end
end

# back up and write a system file as root
def write_root_file(dest_path, content)
  backup_config_file(dest_path)
  dir_path = File.dirname(dest_path)
  return false unless run_priv_logged("mkdir", "-p", dir_path)

  Tempfile.create("root_file") do |tf|
    tf.write(content)
    tf.flush
    run_priv_logged("cp", tf.path, dest_path) && run_priv_logged("chmod", "0644", dest_path)
  end
end

# check if a specific nvidia module option is already present in /etc/modprobe.d/*.conf
def nvreg_option_present?(pattern)
  confs = Dir.exist?("/etc/modprobe.d") ? Dir.glob("/etc/modprobe.d/*.conf").sort : []
  confs.any? do |path|
    raw = File.read(path) rescue nil
    next false unless raw

    raw.lines.any? do |line|
      stripped = line.sub(/#.*\z/, "").strip
      next false if stripped.empty?

      stripped.match?(/\boptions\s+nvidia\b/) && stripped.match?(pattern)
    end
  end
end

# write nvidia sleep and video memory options to modprobe.d
def configure_nvidia_gsp_sleep
  conf_path = "/etc/modprobe.d/nvidia-gsp.conf"
  has_dpm = nvreg_option_present?(/\bNVreg_DynamicPowerManagement\s*=\s*0x02\b/i)
  has_preserve = nvreg_option_present?(/\bNVreg_PreserveVideoMemoryAllocations\s*=\s*1\b/i)
  has_tmp_path = nvreg_option_present?(/\bNVreg_TemporaryFilePath\s*=\s*\/var\/tmp\b/i)

  if has_dpm && has_preserve && has_tmp_path
    say "  NVIDIA sleep and video memory options already configured in /etc/modprobe.d; skipping."
    return false
  end

  desired = <<~MODPROBE
    options nvidia NVreg_DynamicPowerManagement=0x02
    options nvidia NVreg_PreserveVideoMemoryAllocations=1
    options nvidia NVreg_TemporaryFilePath=/var/tmp
  MODPROBE
  write_root_file(conf_path, desired)
  say "  Wrote #{conf_path} with NVreg_DynamicPowerManagement=0x02, NVreg_PreserveVideoMemoryAllocations=1, and NVreg_TemporaryFilePath=/var/tmp."
  true
end

# check if ibt=off is already in bootloader config
def ibt_off_present?
  grub_d = Dir.exist?("/etc/default/grub.d") ? Dir.glob("/etc/default/grub.d/*.cfg").sort : []
  grub_default = File.exist?("/etc/default/grub") ? ["/etc/default/grub"] : []
  entries = %w[/boot/loader/entries /boot/efi/loader/entries /efi/loader/entries]
              .flat_map { |d| Dir.exist?(d) ? Dir.glob(File.join(d, "*.conf")).sort : [] }

  (grub_d + grub_default + entries).any? do |path|
    raw = File.read(path) rescue nil
    next false unless raw

    raw.lines.any? do |line|
      stripped = line.sub(/#.*\z/, "").strip
      next false if stripped.empty?

      stripped.split(/[\s"']+/).include?("ibt=off")
    end
  end
end

# add ibt=off to grub or systemd-boot if needed
def configure_bootloader_ibt_off
  flag = "ibt=off"
  if ibt_off_present?
    say "  #{flag} already present in bootloader configuration; skipping."
    return false
  end

  updated_any = false
  grub_d_dir = "/etc/default/grub.d"
  grub_cfg_file = File.join(grub_d_dir, "99-nvidia-ibt.cfg")

  if Dir.exist?(grub_d_dir) || File.exist?("/etc/default/grub") || which("update-grub") || which("grub-mkconfig") || which("grub2-mkconfig")
    content = "GRUB_CMDLINE_LINUX_DEFAULT=\"$GRUB_CMDLINE_LINUX_DEFAULT #{flag}\"\n"
    if write_root_file(grub_cfg_file, content)
      say "  Wrote #{grub_cfg_file} with #{flag}."
      if which("update-grub")
        run_priv_logged("update-grub")
      elsif which("grub-mkconfig") && File.directory?("/boot/grub")
        run_priv_logged("grub-mkconfig", "-o", "/boot/grub/grub.cfg")
      elsif which("grub2-mkconfig")
        cfg = File.directory?("/boot/grub2") ? "/boot/grub2/grub.cfg" : "/boot/efi/EFI/fedora/grub.cfg"
        run_priv_logged("grub2-mkconfig", "-o", cfg)
      end
      updated_any = true
    end
  end

  entries_dirs = %w[/boot/loader/entries /boot/efi/loader/entries /efi/loader/entries]
  loader_entries = entries_dirs.flat_map { |d| Dir.exist?(d) ? Dir.glob(File.join(d, "*.conf")) : [] }
  if which("bootctl") || !loader_entries.empty?
    loader_entries.each do |entry|
      raw = File.read(entry) rescue nil
      next unless raw

      changed = false
      new_lines = raw.lines.map do |line|
        if line.match?(/^\s*options\b/)
          tokens = line.split
          unless tokens.include?(flag)
            changed = true
            line = "#{line.sub(/\s+\z/, '')} #{flag}\n"
          end
        end
        line
      end

      if changed && write_root_file(entry, new_lines.join)
        say "  Added #{flag} to systemd-boot entry #{entry}."
        updated_any = true
      end
    end
  end

  warn_say "  No supported bootloader configuration found to add #{flag}." unless updated_any
  updated_any
end

# check if coolbits is already set in xorg config
def coolbits_enabled?
  files = []
  files << "/etc/X11/xorg.conf" if File.file?("/etc/X11/xorg.conf")
  if Dir.exist?("/etc/X11/xorg.conf.d")
    files.concat(Dir.glob("/etc/X11/xorg.conf.d/*.conf").sort)
  end

  files.any? do |path|
    raw = File.read(path) rescue nil
    next false unless raw

    raw.lines.any? do |line|
      stripped = line.sub(/#.*\z/, "").strip
      next false if stripped.empty?

      stripped.match?(/\bOption\s+"Coolbits"\s+"([1-9]\d*)"/i)
    end
  end
end

# enable coolbits on x11 sessions
def configure_coolbits
  if wayland_session?
    say "  Wayland session detected; skipping Coolbits X11 configuration."
    return false
  end

  if coolbits_enabled?
    say "  Coolbits is already enabled in X11 configuration; skipping."
    return false
  end

  conf_path = "/etc/X11/xorg.conf.d/20-nvidia-coolbits.conf"
  content = <<~XORG
    Section "Device"
        Identifier     "NVIDIA Card"
        Driver         "nvidia"
        Option         "Coolbits" "28"
    EndSection
  XORG
  if write_root_file(conf_path, content)
    say "  Enabled Coolbits (\"28\") in #{conf_path}."
    true
  else
    false
  end
end

# check for supported nvidia hardware and hybrid setups
def do_hybrid_nvidia_setup(distro, pms)
  gpus = detect_gpus
  if gpus.empty?
    say "  No PCI display controllers detected; skipping hybrid graphics check."
    return true
  end

  nvidia_gpus = gpus.filter_map { |g| classify_nvidia_gpu(g) }
  has_nvidia = !nvidia_gpus.empty?
  has_igpu = gpus.any? { |g| g.match?(/\b(intel|amd|ati|radeon)\b/i) || %w[0x8086 0x1002].any? { |v| g.include?(v) } }
  hybrid = has_nvidia && (has_igpu || gpus.length >= 2)

  say "  Detected display devices:"
  gpus.each { |g| say "    - #{g}" }

  unless has_nvidia
    say "  No NVIDIA GPU detected; skipping."
    return true
  end

  nvidia_gpus.each do |info|
    say "  NVIDIA card classified as: #{info[:series]}"
    unless info[:supported]
      say "  Standard NVIDIA driver installation is not available for #{info[:series]} (supported series include GTX 16-series, RTX 20-series, RTX A-series, and newer)."
      log_line("SKIP standard NVIDIA setup: unsupported/legacy series '#{info[:series]}'")
      return true
    end
  end

  unless hybrid
    say "  Hybrid graphics not detected; skipping."
    return true
  end

  say "  Hybrid graphics configuration detected."
  mod_loaded = nvidia_module_loaded?
  pkg_installed = nvidia_pkg_installed?(distro, pms)
  say "  Current NVIDIA state: kernel_module_loaded=#{mod_loaded ? 'yes' : 'no'}, package_installed=#{pkg_installed ? 'yes' : 'no'}"

  if mod_loaded || pkg_installed
    say "  NVIDIA driver already present; skipping driver package installation."
    apply_tweaks = ask_tty("Check/apply sleep, bootloader, and Xorg tweaks anyway? [y/N]: ")&.strip&.downcase
    if %w[y yes].include?(apply_tweaks)
      modprobe_changed = configure_nvidia_gsp_sleep
      configure_bootloader_ibt_off
      configure_coolbits
      do_ldconfig
      do_initramfs if modprobe_changed
    end
    return true
  end

  answer = ask_tty("Install distro-specific proprietary NVIDIA drivers and sleep/Optimus fixes? [y/N]: ")&.strip&.downcase
  unless %w[y yes].include?(answer)
    say "  Skipping proprietary NVIDIA driver installation."
    return true
  end

  installed = case distro
              when "debian"
                unless pms[:apt]
                  warn_say "  apt-get not available; cannot install NVIDIA driver."
                  false
                else
                  run_retry(2, 5, "apt-get", "update") &&
                    (run_retry(2, 5, "apt-get", "install", "-y", "nvidia-driver-620-open") ||
                     run_retry(2, 5, "apt-get", "install", "-y", "nvidia-driver-620") ||
                     run_retry(2, 5, "apt-get", "install", "-y", "nvidia-driver"))
                end
              when "arch"
                has_headers?(distro, pms) || install_headers(distro, pms)
                if pms[:pacman]
                  run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "nvidia") ||
                    run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "nvidia-dkms")
                else
                  warn_say "  pacman not available; cannot install NVIDIA driver."
                  false
                end
              when "fedora"
                unless pms[:dnf]
                  warn_say "  dnf not available; cannot install NVIDIA driver."
                  false
                else
                  run_retry(2, 5, "dnf", "install", "-y", "akmod-nvidia")
                end
              else
                warn_say "  No automated proprietary NVIDIA driver mapping for '#{distro}'."
                false
              end

  return false unless installed

  modprobe_changed = configure_nvidia_gsp_sleep
  configure_bootloader_ibt_off
  configure_coolbits
  do_ldconfig
  do_initramfs if modprobe_changed
  true
end

# read total ram size in bytes from /proc/meminfo
def total_system_ram_bytes
  return nil unless File.readable?("/proc/meminfo")

  File.readlines("/proc/meminfo", chomp: true).each do |line|
    if line.start_with?("MemTotal:")
      kb = line.split[1].to_i
      return kb * 1024 if kb.positive?
    end
  end
  nil
end

# list active zram swap devices
def zram_active_devices
  return [] unless File.readable?("/proc/swaps")

  File.readlines("/proc/swaps", chomp: true).drop(1).filter_map do |line|
    parts = line.split
    next if parts.empty?

    dev = parts[0]
    next unless dev.include?("zram")

    { device: dev, size_kb: parts[2].to_i }
  end
end

# check if zram tools or modules are available
def zram_installed?
  return true if %w[zramctl zram-init zram-generator systemd-zram-setup].any? { |c| which(c) }
  return true if File.exist?("/etc/systemd/zram-generator.conf") || File.exist?("/etc/default/zram-config")

  modprobe_out, st = Open3.capture2("modinfo", "zram", err: File::NULL)
  return true if st.success? && !modprobe_out.to_s.empty?

  !zram_active_devices.empty?
end

# check if zram already has a config or active device
def zram_configured?
  %w[
    /etc/systemd/zram-generator.conf
    /etc/default/zram-config
    /etc/conf.d/zram-init
    /etc/zram.conf
  ].any? { |p| File.exist?(p) } || !zram_active_devices.empty?
end

# install zram generator or tools for the distro
def install_zram_pkg(distro, pms)
  say "  Installing zram tooling..."
  case distro
  when "debian"
    return false unless pms[:apt]

    run_retry(2, 5, "apt-get", "update") &&
      (run_priv_logged("apt-get", "install", "-y", "systemd-zram-generator") ||
       run_priv_logged("apt-get", "install", "-y", "zram-tools"))
  when "arch"
    return false unless pms[:pacman]

    run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "zram-generator")
  when "fedora"
    return false unless pms[:dnf]

    run_retry(2, 5, "dnf", "install", "-y", "zram-generator")
  else
    warn_say "  No automatic zram package mapping for '#{distro}'."
    false
  end
end

# save zram size percentage in systemd-zram-generator.conf
def write_zram_generator_percent(pct)
  conf_path = "/etc/systemd/zram-generator.conf"
  content = <<~ZRAM
    [zram0]
    zram-fraction = #{(pct / 100.0).round(2)}
    compression-algorithm = zstd
  ZRAM
  return false unless write_root_file(conf_path, content)

  say "  Wrote #{conf_path} with #{pct}% of total system RAM."
  if systemd_available?
    run_priv_logged("systemctl", "daemon-reload")
    run_priv_logged("systemctl", "restart", "systemd-zram-setup@zram0.service")
  end
  true
end

# check if running linux kernel is 5.8 or newer
def kernel_at_least_5_8?
  rel = Etc.uname[:release].to_s
  match = rel.match(/\A(\d+)\.(\d+)/)
  return false unless match

  major = match[1].to_i
  minor = match[2].to_i
  (major > 5) || (major == 5 && minor >= 8)
end

# read current vm.swappiness setting
def current_swappiness
  raw = File.read("/proc/sys/vm/swappiness").strip rescue ""
  raw.empty? ? nil : raw.to_i
end

# configure zram size and vm.swappiness interactively
def do_zram_and_swappiness(distro, pms)
  ok = true
  mem_bytes = total_system_ram_bytes
  mem_gib = mem_bytes ? (mem_bytes.to_f / (1024**3)).round(1) : nil

  installed = zram_installed?
  active = zram_active_devices
  configured = zram_configured?

  say "  ZRAM status: installed=#{installed ? 'yes' : 'no'}, active_devices=#{active.length}, configured=#{configured ? 'yes' : 'no'}"
  say "  Total system RAM: #{mem_gib} GiB" if mem_gib

  unless installed
    ans = ask_tty("ZRAM is not installed. Install zram now? [y/N]: ")&.strip&.downcase
    if %w[y yes].include?(ans)
      installed = install_zram_pkg(distro, pms)
      ok = false unless installed
      configured = zram_configured?
    else
      say "  Skipping zram installation."
    end
  end

  if installed && !configured
    ans = ask_tty("ZRAM is installed but not configured yet. Configure zram percentage of total RAM now? [y/N]: ")&.strip&.downcase
    if %w[y yes].include?(ans)
      pct_raw = ask_tty("Enter zram size as percentage of total system RAM (e.g. 25, 50, 100): ")&.strip
      pct = pct_raw.to_i
      if pct_raw&.match?(/\A\d+\z/) && pct.between?(1, 200)
        ok = false unless write_zram_generator_percent(pct)
      else
        warn_say "  Invalid percentage '#{pct_raw}'; skipping zram configuration."
      end
    end
  elsif installed && configured
    ans = ask_tty("ZRAM is already configured. Would you like to increase/set the zram size (% of total system RAM)? [y/N]: ")&.strip&.downcase
    if %w[y yes].include?(ans)
      pct_raw = ask_tty("Enter desired zram size in percent of total system RAM (1-200): ")&.strip
      pct = pct_raw.to_i
      if pct_raw&.match?(/\A\d+\z/) && pct.between?(1, 200)
        if mem_bytes
          target_mib = ((mem_bytes * (pct / 100.0)) / (1024**2)).round
          say "  Target zram size at #{pct}% of RAM: ~#{target_mib} MiB"
        end
        ok = false unless write_zram_generator_percent(pct)
      else
        warn_say "  Invalid percentage '#{pct_raw}'; skipping zram size update."
      end
    end
  end

  cur_swap = current_swappiness
  say "  Current vm.swappiness: #{cur_swap || 'unknown'} | Kernel: #{Etc.uname[:release]}"
  swap_ans = ask_tty("Would you like to adjust vm.swappiness? [y/N]: ")&.strip&.downcase
  if %w[y yes].include?(swap_ans)
    k58_ok = kernel_at_least_5_8?
    max_swap = k58_ok ? 200 : 100
    prompt_hint = if k58_ok
                    "Enter swappiness percentage (0-200; >100 supported on kernel 5.8+): "
                  else
                    "Enter swappiness percentage (0-100; >100 requires kernel 5.8+): "
                  end
    val_raw = ask_tty(prompt_hint)&.strip
    val = val_raw.to_i
    if val_raw.nil? || !val_raw.match?(/\A\d+\z/) || val < 0
      warn_say "  Invalid swappiness value '#{val_raw}'; skipping."
    elsif val > 100 && !k58_ok
      warn_say "  Swappiness above 100% (#{val}) requires Linux kernel 5.8 or newer (current: #{Etc.uname[:release]}). Skipping."
      log_line("Refused swappiness=#{val} on kernel < 5.8 (#{Etc.uname[:release]})")
    elsif val > max_swap
      warn_say "  Swappiness value #{val} exceeds maximum #{max_swap}. Skipping."
    else
      sysctl_conf = "/etc/sysctl.d/99-swappiness.conf"
      ok = false unless write_root_file(sysctl_conf, "vm.swappiness = #{val}\n") &&
                        run_priv_logged("sysctl", "-w", "vm.swappiness=#{val}")
      say "  Set vm.swappiness to #{val}%." if ok
    end
  end

  ok
end

# install homebrew quietly and add it to path if installation succeeds
def do_install_homebrew(distro, pms)
  if brew_installed?(pms)
    pms[:brew] = true
    brew_bin = resolve_brew_bin
    configure_brew_path_in_shell_profile(brew_bin) if brew_bin
    say "  Homebrew is already installed."
    return true
  end

  unless install_git_for_distro(distro, pms)
    warn_say "  Git is required before installing Homebrew."
    return false
  end

  deps_ok = case distro
            when "debian"
              pms[:apt] && run_retry(2, 5, "apt-get", "install", "-y", "build-essential", "procps", "curl", "file", "git")
            when "arch"
              pms[:pacman] && run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", "base-devel", "procps-ng", "curl", "file", "git")
            when "fedora"
              pms[:dnf] &&
                run_retry(2, 5, "dnf", "group", "install", "-y", "development-tools") &&
                run_retry(2, 5, "dnf", "install", "-y", "procps-ng", "curl", "file")
            else
              true
            end

  return false unless deps_ok

  need_cmd("curl", distro, pms)
  unless which("curl") && which("bash")
    warn_say "  Both curl and bash are required to install Homebrew."
    return false
  end

  say "  Installing Homebrew quietly..."
  installer_url = "https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"
  cmd = "NONINTERACTIVE=1 /bin/bash -c \"$(curl -fsSL #{installer_url.shellescape})\" >/dev/null 2>&1"
  if run_retry(2, 5, cmd, interactive: false, mode: :human) && brew_installed?(pms)
    pms[:brew] = true
    brew_bin = resolve_brew_bin
    configure_brew_path_in_shell_profile(brew_bin) if brew_bin
    say "  Homebrew installed."
    true
  else
    warn_say "  Homebrew installation did not complete."
    false
  end
end

# install flatpak for the current distro
def do_install_flatpak(distro, pms)
  if flatpak_installed?(pms)
    pms[:flatpak] = true
    say "  Flatpak is already installed."
    return true
  end

  pkgs = FLATPAK_PKGS[distro]
  unless pkgs
    warn_say "  No Flatpak package mapping configured for distro '#{distro}'."
    return false
  end

  installed = case distro
              when "debian"
                pms[:apt] && run_retry(2, 5, "apt-get", "install", "-y", *pkgs)
              when "arch"
                pms[:pacman] && run_retry(2, 5, "pacman", "-S", "--noconfirm", "--needed", *pkgs)
              when "fedora"
                pms[:dnf] && run_retry(2, 5, "dnf", "install", "-y", *pkgs)
              else
                false
              end

  unless installed
    warn_say "  Failed to install Flatpak packages (#{pkgs.join(', ')}) on '#{distro}'."
    return false
  end

  pms[:flatpak] = flatpak_installed?(pms)
  true
end

# add the flathub flatpak repo if missing
def do_setup_flathub(pms)
  unless flatpak_installed?(pms)
    warn_say "  Flatpak is not installed; skipping Flathub setup."
    return false
  end

  pms[:flatpak] = true
  run_retry(2, 3, "flatpak", "remote-add", "--if-not-exists", "flathub", "https://dl.flathub.org/repo/flathub.flatpakrepo", mode: :human)
end

# update system packages for debian, arch, or fedora
def do_pkg_updates(distro, pms, is_mint = false)
  case distro
  when "debian"
    return false unless pms[:apt]

    stop_apt_procs(distro, pms)
    locks = %w[
      /var/lib/dpkg/lock-frontend
      /var/lib/dpkg/lock
      /var/cache/apt/archives/lock
      /var/lib/apt/lists/lock
    ]
    if need_cmd("fuser", distro, pms)
      locks.each do |lf|
        run_priv_logged("rm", "-f", lf) if File.exist?(lf) && !run_priv_logged("fuser", lf)
      end
    else
      locks.each { |lf| run_priv_logged("rm", "-f", lf) }
    end

    if is_mint
      say "  Linux Mint detected at startup; unblocking and installing snapd during package maintenance..."
      install_linux_mint_snapd(pms)
    end

    run_priv_logged("dpkg", "--configure", "-a") if pms[:dpkg]
    return false unless run_retry(3, 5, "apt-get", "update")
    return false unless run_retry(2, 5, "apt-get", "-f", "install", "-y")

    say "  Running interactive apt-get dist-upgrade so package removals are visible..."
    upgraded = run_interactive_logged(*priv_cmd("apt-get", "dist-upgrade", "--autoremove", "--purge")) ||
               run_interactive_logged(*priv_cmd("apt-get", "upgrade", "--autoremove", "--purge"))
    run_priv_logged("dpkg", "--configure", "-a") if pms[:dpkg]
    upgraded
  when "arch"
    pacman_ok = true
    if pms[:pacman]
      run_priv_logged("rm", "-f", "/var/lib/pacman/db.lck") if File.exist?("/var/lib/pacman/db.lck")
      pacman_ok = run_retry(3, 5, "pacman", "-Syu", "--noconfirm")
      return false unless pacman_ok
    end
    aur_ok = update_aur(pms)
    pacman_ok && aur_ok
  when "fedora"
    return false unless pms[:dnf]

    run_retry(3, 5, "dnf", "upgrade", "-y", "--refresh") &&
      run_priv_logged("dnf", "autoremove", "-y")
  else
    say "  Skipping native updates for '#{distro}'."
    true
  end
end

# remove unused orphan packages
def do_remove_orphans(distro, pms)
  case distro
  when "arch"
    return false unless pms[:pacman]

    out, st = Open3.capture2("pacman", "-Qtdq", err: File::NULL)
    orphans = st.success? ? out.split : []
    if orphans.empty?
      say "  No orphan packages found."
      return true
    end
    run_priv_logged("pacman", "-Rns", "--noconfirm", *orphans)
  when "debian"
    return false unless pms[:apt]

    run_priv_logged("apt-get", "autoremove", "-y", "--purge")
  when "fedora"
    return false unless pms[:dnf]

    run_priv_logged("dnf", "autoremove", "-y")
  else
    say "  Orphan package removal not applicable for '#{distro}'."
    true
  end
end

# update and clean up homebrew packages if installed
def do_brew_updates(pms)
  unless brew_installed?(pms)
    say "  Homebrew not installed."
    return true
  end

  brew_bin = resolve_brew_bin
  unless brew_bin
    warn_say "  Homebrew binary not found."
    return false
  end

  pms[:brew] = true
  run_retry(2, 5, brew_bin, "update", mode: :human) &&
    run_retry(2, 5, brew_bin, "upgrade", mode: :human) &&
    run_human_logged(brew_bin, "autoremove")
end

# update flatpak apps, repair user repo, and clean unused runtimes
def do_flatpak(pms)
  unless flatpak_installed?(pms)
    say "  Flatpak not installed."
    return true
  end

  pms[:flatpak] = true
  run_retry(2, 5, "flatpak", "update", "-y", "--noninteractive", mode: :human) &&
    run_human_logged("flatpak", "repair", "--user") &&
    (run_human_logged("flatpak", "uninstall", "--unused", "-y", "--force-remove", "--noninteractive") ||
     run_human_logged("flatpak", "uninstall", "--unused", "-y", "--noninteractive"))
end

# refresh snaps and remove old disabled revisions
def do_snap(distro, pms, os_rel = {})
  unless ensure_snap_installed(distro, pms, os_rel)
    say "  Snap not installed; skipping snap refresh."
    return true
  end

  ok = run_retry(2, 5, "snap", "refresh")
  out, st = Open3.capture2("snap", "list", "--all", err: File::NULL)
  if st.success?
    out.lines.each do |line|
      next unless line.include?("disabled")

      name, _, rev = line.split
      run_priv_logged("snap", "remove", name, "--revision=#{rev}") if name && rev
    end
  end
  ok
end

# pull updates for git folders inside ~/build
def do_git_repos_update(distro = "other", pms = {})
  unless install_git_for_distro(distro, pms)
    warn_say "  Git unavailable; skipping ~/build repositories."
    return false
  end

  build_dir = File.join(caller_home_dir, "build")
  unless File.directory?(build_dir)
    say "  Directory #{build_dir} does not exist; skipping."
    return true
  end

  dirs = Dir.children(build_dir)
            .map { |name| [name, File.join(build_dir, name)] }
            .select { |_, path| File.directory?(path) }
            .sort_by { |name, _| name }

  if dirs.empty?
    say "  No subdirectories found in #{build_dir}."
    return true
  end

  all_ok = true
  dirs.each do |name, path|
    unless File.exist?(File.join(path, ".git")) ||
           run_human_logged("git", "-C", path, "rev-parse", "--is-inside-work-tree")
      say "  === #{name} (not a git repo, skipping) ==="
      next
    end

    say "  === #{name} ==="
    all_ok = false unless run_retry(2, 3, "git", "pull", chdir: path, mode: :human)
  end
  all_ok
end

# clean old package files and caches
def do_cache_cleanup(distro, pms)
  ok = case distro
       when "debian"
         apt_ok = if pms[:apt]
                    run_priv_logged("apt-get", "autoclean", "-y") &&
                      run_priv_logged("apt-get", "clean")
                  else
                    true
                  end
         dpkg_ok = if pms[:dpkg]
                     out, st = Open3.capture2("dpkg", "-l", err: File::NULL)
                     rc = st.success? ? out.lines.select { |l| l.start_with?("rc") }.filter_map { |l| l.split[1] } : []
                     rc.empty? ? true : run_priv_logged("dpkg", "--purge", *rc)
                   else
                     true
                   end
         apt_ok && dpkg_ok
       when "arch"
         if pms[:pacman]
           if need_cmd("paccache", distro, pms)
             run_priv_logged("paccache", "-rk2")
           else
             run_priv_logged("pacman", "-Sc", "--noconfirm")
           end
         else
           true
         end
       when "fedora"
         pms[:dnf] ? run_priv_logged("dnf", "clean", "all") : true
       else
         say "  Skipping native cache cleanup for '#{distro}'."
         true
       end

  if brew_installed?(pms)
    brew_bin = resolve_brew_bin
    ok = false unless brew_bin && run_human_logged(brew_bin, "cleanup", "--prune=all")
  end
  ok
end

# refresh shared library cache
def do_ldconfig
  if which("ldconfig")
    run_priv_logged("ldconfig")
  else
    say "  ldconfig not found; skipping."
    true
  end
end

# rebuild initramfs if needed (once per 24 hours)
def do_initramfs
  if which("update-initramfs")
    if stamp_stale?("initramfs")
      ok = run_priv_logged("update-initramfs", "-u", "-k", "all") ||
           run_priv_logged("update-initramfs", "-u")
      record_stamp!("initramfs") if ok
      ok
    else
      say "  update-initramfs run within 24h; skipping."
      true
    end
  elsif which("dracut")
    if stamp_stale?("initramfs")
      ok = run_priv_logged("dracut", "--force", "--regenerate-all")
      record_stamp!("initramfs") if ok
      ok
    else
      say "  dracut run within 24h; skipping."
      true
    end
  elsif which("mkinitcpio")
    if stamp_stale?("initramfs")
      ok = run_priv_logged("mkinitcpio", "-P")
      record_stamp!("initramfs") if ok
      ok
    else
      say "  mkinitcpio run within 24h; skipping."
      true
    end
  else
    say "  No initramfs tool found; skipping."
    true
  end
end

# install kernel headers
def do_kernel_modules(distro, pms)
  install_headers(distro, pms)
end

# set up virtualbox; only run vboxconfig/vboxdrv for upstream installs or when scripts exist
def do_vbox_setup(distro, pms, os_rel)
  install_ok, installed_now, install_source = maybe_install_vbox(distro, pms, os_rel)
  return false unless install_ok || vbox_present?(distro, pms)

  unless vbox_present?(distro, pms)
    say "  VirtualBox not installed; skipping module setup."
    return true
  end

  if install_source == :distro
    say "  Distro VirtualBox package installed; skipping vboxconfig/vboxdrv module build."
    return true
  end

  if distro == "arch"
    return false unless install_arch_vbox_dkms_deps(pms)
  elsif distro == "fedora"
    return false unless install_fedora_vbox_kernel_pkgs(pms)
  end

  unless has_headers?(distro, pms) || install_headers(distro, pms)
    warn_say "  VirtualBox depends on kernel modules/headers, which are unavailable; skipping vboxconfig."
    return false
  end

  group_ok = add_user_to_vboxusers
  has_vbox_script = File.executable?("/sbin/vboxconfig") || which("vboxconfig") || File.executable?("/usr/lib/virtualbox/vboxdrv.sh")
  cfg_ok = has_vbox_script ? run_vboxconfig_cmd(force: installed_now) : true
  mod_ok = has_vbox_script ? load_vboxdrv_module : true

  group_ok && cfg_ok && mod_ok
end

# back up and regenerate grub config if available
def do_bootloader
  backup_config_file("/etc/default/grub")
  backup_config_file("/boot/grub/grub.cfg")
  if which("update-grub")
    run_priv_logged("update-grub")
  elsif which("grub-mkconfig") && File.directory?("/boot/grub")
    run_priv_logged("grub-mkconfig", "-o", "/boot/grub/grub.cfg")
  elsif which("grub2-mkconfig")
    cfg = File.directory?("/boot/grub2") ? "/boot/grub2/grub.cfg" : "/boot/efi/EFI/fedora/grub.cfg"
    run_priv_logged("grub2-mkconfig", "-o", cfg)
  else
    say "  No supported bootloader generator found; skipping."
    true
  end
end

# rotate logs and shrink systemd journal
def do_logs(distro, pms)
  ok = true
  if need_cmd("logrotate", distro, pms) && File.exist?("/etc/logrotate.conf")
    backup_config_file("/etc/logrotate.conf")
    ok = false unless run_priv_logged("logrotate", "-f", "/etc/logrotate.conf")
  end

  if which("journalctl")
    ok = false unless run_priv_logged("journalctl", "--rotate") &&
                      run_priv_logged("journalctl", "--vacuum-size=1M")
  end
  ok
end

# clear old thumbnail cache files
def do_thumbnail_cleanup
  home = caller_home_dir.to_s
  if home.empty?
    say "  HOME not set; skipping thumbnail cleanup."
    return true
  end

  thumbs = File.join(home, ".cache", "thumbnails")
  unless File.directory?(thumbs)
    say "  Thumbnail cache not found; skipping."
    return true
  end

  run_human_logged("find", thumbs, "-mindepth", "1", "-maxdepth", "2", "-exec", "rm", "-rf", "{}", "+")
rescue StandardError => e
  log_line("Thumbnail cleanup error: #{e.message}")
  false
end

# sort and deduplicate ~/.bash_history after backing it up
def do_bash_history_sort
  home = caller_home_dir.to_s
  if home.empty?
    say "  HOME not set; skipping bash history sort."
    return true
  end

  hist = File.join(home, ".bash_history")
  unless File.exist?(hist)
    say "  ~/.bash_history not found; skipping."
    return true
  end

  unless which("sort")
    warn_say "  sort command not found; skipping bash history sort."
    return false
  end

  backup_config_file(hist)
  cmd = "tmp=$(mktemp) && sort -u #{hist.shellescape} > \"$tmp\" && mv \"$tmp\" #{hist.shellescape}"
  run_human_logged("/bin/sh", "-c", cmd)
end

# run fstrim on supported filesystems
def do_filesystem_trim(distro, pms)
  if need_cmd("fstrim", distro, pms)
    run_priv_logged("fstrim", "-av") || run_priv_logged("fstrim", "/")
  else
    say "  fstrim not available; skipping."
    true
  end
end

# flush disk buffers and drop kernel page/slab caches
def do_drop_caches
  drop_path = "/proc/sys/vm/drop_caches"
  unless File.exist?(drop_path)
    say "  #{drop_path} not found; skipping."
    return true
  end

  run_quiet_logged("sync") && run_priv_logged("sh", "-c", "echo 3 > #{drop_path.shellescape}")
end

# put section headings and items into one flat list for scrolling
def build_menu_rows(steps)
  rows = []
  current_cat = nil
  steps.each_with_index do |st, idx|
    if st[:category] != current_cat
      current_cat = st[:category]
      rows << { type: :header, label: current_cat, step_index: nil }
    end
    rows << { type: :step, label: st[:title], step_index: idx }
  end
  rows
end

# interactive curses checklist menu
def select_steps_curses(steps)
  selected = steps.map { |st| st[:default_selected] == true }
  rows = build_menu_rows(steps)
  row_cursor = rows.index { |r| r[:type] == :step } || 0
  scroll_offset = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.init_pair(2, Curses::COLOR_GREEN, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.init_pair(3, Curses::COLOR_YELLOW, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    list_start_y = 4
    visible_rows = [max_y - list_start_y - 3, 1].max

    if row_cursor < scroll_offset
      scroll_offset = row_cursor
    elsif row_cursor >= scroll_offset + visible_rows
      scroll_offset = row_cursor - visible_rows + 1
    end
    max_scroll = [rows.length - visible_rows, 0].max
    scroll_offset = scroll_offset.clamp(0, max_scroll)

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr("System Maintenance Selection (Categories A / B / C)")
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("j/k: move | Space: toggle | a: all | r: routine default | n: none | Enter: run | q: quit")

    visible_slice = rows[scroll_offset, visible_rows] || []
    visible_slice.each_with_index do |r, offset_idx|
      r_idx = scroll_offset + offset_idx
      y = list_start_y + offset_idx
      width = [max_x - 4, 24].max
      is_cur = (r_idx == row_cursor)

      win.setpos(y, 2)
      if r[:type] == :header
        hdr_text = "--- #{r[:label]} ---".ljust(width)[0, width]
        win.attron(Curses::A_BOLD)
        win.attron(Curses::color_pair(3)) if Curses.has_colors?
        win.addstr(hdr_text)
        win.attroff(Curses::color_pair(3)) if Curses.has_colors?
        win.attroff(Curses::A_BOLD)
      else
        s_idx = r[:step_index]
        mark = selected[s_idx] ? "[*]" : "[ ]"
        line = "  #{mark} #{r[:label]}".ljust(width)[0, width]

        if is_cur && Curses.has_colors?
          win.attron(Curses::color_pair(1) | Curses::A_BOLD)
          win.addstr(line)
          win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
        else
          win.attron(Curses::color_pair(2)) if selected[s_idx] && Curses.has_colors?
          win.addstr(line)
          win.attroff(Curses::color_pair(2)) if selected[s_idx] && Curses.has_colors?
        end
      end
    end

    chosen_count = selected.count(true)
    status_y = [list_start_y + visible_slice.length + 1, max_y - 2].min
    range_hint = if rows.length > visible_rows
                   " (row #{scroll_offset + 1}-#{[scroll_offset + visible_slice.length, rows.length].min}/#{rows.length})"
                 else
                   ""
                 end
    win.setpos(status_y, 2)
    win.addstr("Selected: #{chosen_count}/#{steps.length}#{range_hint}  |  Log dir: #{File.basename(LOGS_DIR)}")

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      row_cursor = (row_cursor - 1) % rows.length
      row_cursor = (row_cursor - 1) % rows.length if rows[row_cursor][:type] == :header
    when Curses::KEY_DOWN, "j", "J"
      row_cursor = (row_cursor + 1) % rows.length
      row_cursor = (row_cursor + 1) % rows.length if rows[row_cursor][:type] == :header
    when " "
      if rows[row_cursor][:type] == :step
        s_idx = rows[row_cursor][:step_index]
        selected[s_idx] = !selected[s_idx]
      end
    when "a", "A"
      selected.fill(true)
    when "r", "R"
      steps.each_with_index { |st, i| selected[i] = (st[:default_selected] == true) }
    when "n", "N"
      selected.fill(false)
    when 10, 13, Curses::KEY_ENTER
      confirmed = true
      break
    when "q", "Q", 27
      confirmed = false
      break
    end
  end

  confirmed ? steps.each_with_index.filter_map { |st, i| { step: st, index: i } if selected[i] } : nil
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

# plain text menu fallback when curses is not available
def select_steps_fallback(steps)
  unless File.readable?("/dev/tty")
    warn_say "No TTY available; running default routine steps."
    return steps.each_with_index.filter_map { |st, i| { step: st, index: i } if st[:default_selected] }
  end

  say "Curses gem not found; enter step numbers (e.g. 1,2,5), 'default', 'all', or 'q' to cancel:"
  current_cat = nil
  steps.each_with_index do |st, idx|
    if st[:category] != current_cat
      current_cat = st[:category]
      say "\n#{current_cat}:"
    end
    def_tag = st[:default_selected] ? " [default]" : ""
    say "  #{idx + 1}. #{st[:title]}#{def_tag}"
  end

  loop do
    input = ask_tty("Steps [default/all/1,2,.../q]: ")&.strip&.downcase
    case input
    when nil, "q", "quit", "c", "cancel"
      return nil
    when "", "d", "default", "r", "routine"
      return steps.each_with_index.filter_map { |st, i| { step: st, index: i } if st[:default_selected] }
    when "a", "all"
      return steps.each_with_index.map { |st, i| { step: st, index: i } }
    else
      nums = input.split(",").map(&:strip).reject(&:empty?)
      if !nums.empty? && nums.all? { |n| n.match?(/\A\d+\z/) && n.to_i.between?(1, steps.length) }
        idxs = nums.map { |n| n.to_i - 1 }.uniq.sort
        return idxs.map { |i| { step: steps[i], index: i } }
      end
      say "Enter comma-separated step numbers (1-#{steps.length}), 'default', 'all', or 'q'."
    end
  end
end

# pick which steps to run based on flags or menu choice
def select_steps(steps, routine_cat)
  if CLI_OPTS[:auto_section_a]
    say "Flag -u passed; running all #{routine_cat} steps automatically."
    return steps.each_with_index.filter_map { |st, i| { step: st, index: i } if st[:category] == routine_cat }
  end

  if HAS_CURSES && File.readable?("/dev/tty")
    select_steps_curses(steps)
  else
    select_steps_fallback(steps)
  end
end

# run one maintenance or setup step and record pass/fail
def run_single_step(entry, results)
  st = entry[:step]
  idx = entry[:index]
  log_path = step_log_path(st[:title])

  say "\n==> [#{st[:category]}] #{st[:title]} (log: #{File.basename(log_path)})"
  log_line("=== STEP START: #{st[:title]} (#{st[:category]}) ===", log_path)

  ok = begin
    prev_log = Thread.current[:step_log_file]
    Thread.current[:step_log_file] = log_path
    begin
      !!st[:fn].call
    ensure
      Thread.current[:step_log_file] = prev_log
    end
  rescue StandardError => e
    log_line("STEP EXCEPTION (#{st[:title]}): #{e.class}: #{e.message}", log_path)
    warn_say "  Error in '#{st[:title]}': #{e.message}"
    false
  end

  results[idx] = ok
  log_line("=== STEP END: #{st[:title]} -> #{ok ? 'SUCCESS' : 'FAILED'} ===", log_path)
  log_line("Step '#{st[:title]}' -> #{ok ? 'SUCCESS' : 'FAILED'} (log: #{File.basename(log_path)})", MAIN_LOG_FILE)
  ok
end

# run a group of steps at the same time
def run_concurrent_group(entries, results)
  say "\n==> Running #{entries.map { |e| e[:step][:title] }.join(', ')} concurrently..."
  threads = entries.map do |entry|
    Thread.new(entry) { |item| run_single_step(item, results) }
  end
  threads.each(&:join)
end

# check cpu architecture (x86_64 only)
arch = Etc.uname[:machine] || RbConfig::CONFIG["host_cpu"] || "unknown"
abort "Unsupported arch '#{arch}' (x86_64 only)." unless arch == "x86_64"

# detect os details and installed package managers
os_rel = read_os_release
distro = detect_distro(os_rel)
is_mint = linux_mint?(os_rel)
log_line("Startup OS detection: rev=#{SCRIPT_REVISION}, distro=#{distro}, is_mint=#{is_mint}, systemd=#{systemd_available?}, ID=#{os_rel['ID']}, VERSION_ID=#{os_rel['VERSION_ID']}", MAIN_LOG_FILE)
pms = {
  apt: which("apt-get"),
  dpkg: which("dpkg"),
  pacman: which("pacman"),
  yay: which("yay"),
  paru: which("paru"),
  dnf: which("dnf"),
  brew: which("brew"),
  flatpak: which("flatpak"),
  snap: which("snap")
}

cat_a = "Category A — Routine maintenance"
cat_b = "Category B — System administration"
cat_c = "Category C — Advanced diagnostics"

threaded_update_titles = ["Flatpak updates", "Snap updates", "Homebrew updates"].freeze

all_steps = [
  # daily tasks
  { category: cat_a, default_selected: true, title: "Native package updates", fn: -> { do_pkg_updates(distro, pms, is_mint) } },
  { category: cat_a, default_selected: true, title: "Flatpak updates", fn: -> { do_flatpak(pms) } },
  { category: cat_a, default_selected: true, title: "Snap updates", fn: -> { do_snap(distro, pms, os_rel) } },
  { category: cat_a, default_selected: true, title: "Homebrew updates", fn: -> { do_brew_updates(pms) } },
  { category: cat_a, default_selected: true, title: "Package cache cleanup", fn: -> { do_cache_cleanup(distro, pms) } },
  { category: cat_a, default_selected: true, title: "Filesystem trim", fn: -> { do_filesystem_trim(distro, pms) } },
  { category: cat_a, default_selected: true, title: "Git repositories in ~/build", fn: -> { do_git_repos_update(distro, pms) } },
  { category: cat_a, default_selected: true, title: "Thumbnail cleanup", fn: -> { do_thumbnail_cleanup } },
  { category: cat_a, default_selected: true, title: "Bash history alphabetical sort", fn: -> { do_bash_history_sort } },

  # setup tasks
  { category: cat_b, default_selected: false, title: "Kernel headers", fn: -> { do_kernel_modules(distro, pms) } },
  { category: cat_b, default_selected: false, title: "NVIDIA driver setup", fn: -> { do_hybrid_nvidia_setup(distro, pms) } },
  { category: cat_b, default_selected: false, title: "ZRAM & swappiness setup", fn: -> { do_zram_and_swappiness(distro, pms) } },
  { category: cat_b, default_selected: false, title: "VirtualBox modules", fn: -> { do_vbox_setup(distro, pms, os_rel) } },
  { category: cat_b, default_selected: false, title: "Bootloader regeneration", fn: -> { do_bootloader } },
  { category: cat_b, default_selected: false, title: "Install Homebrew", fn: -> { do_install_homebrew(distro, pms) } },
  { category: cat_b, default_selected: false, title: "Install Flatpak", fn: -> { do_install_flatpak(distro, pms) } },
  { category: cat_b, default_selected: false, title: "Setup Flathub", fn: -> { do_setup_flathub(pms) } },
  { category: cat_b, default_selected: false, title: "Enable RPM Fusion (Fedora)", fn: -> { do_enable_rpmfusion(distro, pms) } },
  { category: cat_b, default_selected: false, title: "Build git, yay & deps (Arch)", fn: -> { do_build_yay_arch(distro, pms) } },
  { category: cat_b, default_selected: false, title: "Common utilities", fn: -> { do_common_utilities(distro, pms) } },
  { category: cat_b, default_selected: false, title: "Orphan package removal", fn: -> { do_remove_orphans(distro, pms) } },
  { category: cat_b, default_selected: false, title: "ldconfig", fn: -> { do_ldconfig } },
  { category: cat_b, default_selected: false, title: "initramfs", fn: -> { do_initramfs } },

  # heavy or check tasks
  { category: cat_c, default_selected: false, title: "Drop caches (3)", fn: -> { do_drop_caches } },
  { category: cat_c, default_selected: false, title: "Aggressive log cleanup", fn: -> { do_logs(distro, pms) } }
]

chosen_entries = select_steps(all_steps, cat_a)
if chosen_entries.nil?
  say "Cancelled before making any changes."
  exit 0
end

# save pass or fail for each step for the end summary
results = Array.new(all_steps.length, nil)

say "Rev: #{SCRIPT_REVISION} | Arch: #{arch} | Distro: #{distro} | Mint: #{is_mint ? 'yes' : 'no'} | Init: #{systemd_available? ? 'systemd+cron' : 'cron'} | Session: #{wayland_session? ? 'Wayland' : 'X11/TTY'}"
say "PMs: #{pms.select { |_, v| v }.keys.join(', ')}"
say "Backups dir: #{BACKUP_DIR}"
say "Logs dir: #{LOGS_DIR} (run log: #{File.basename(MAIN_LOG_FILE)})"

# run flatpak, snap, and brew together when chosen, while keeping apt and pacman one at a time
pending_threaded = []
flush_threaded = lambda do
  return if pending_threaded.empty?

  if pending_threaded.length == 1
    run_single_step(pending_threaded.shift, results)
  else
    batch = pending_threaded.dup
    pending_threaded.clear
    run_concurrent_group(batch, results)
  end
end

chosen_entries.each do |entry|
  title = entry[:step][:title]
  if threaded_update_titles.include?(title)
    pending_threaded << entry
  else
    flush_threaded.call
    run_single_step(entry, results)
  end
end
flush_threaded.call

# print final summary table
say "\n================ Summary ================"
all_steps.each_with_index do |st, idx|
  status_mark = case results[idx]
                when true  then "[✓]"
                when false then "[✗]"
                else            "[ ]"
                end
  say "#{status_mark} #{st[:title]} (#{st[:category]})"
end
say "========================================="
say "Config backups saved in: #{BACKUP_DIR}"
say "Per-step logs saved in: #{LOGS_DIR}"

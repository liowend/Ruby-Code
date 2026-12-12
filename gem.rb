#!/usr/bin/env ruby
# frozen_string_literal: true

require "base64"
require "etc"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "optparse"
require "rbconfig"
require "shellwords"
require "tempfile"
require "uri"
require "zlib"

# easy to edit script version number
SCRIPT_REVISION = "2026.12.12.39"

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
  when "apt-get", "dnf"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "pacman", "yay", "paru", "brew", "snap", "dracut"
    args.include?("--verbose") ? args : args + ["--verbose"]
  when "flatpak", "logrotate", "fstrim"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "git"
    if args[1] == "pull" || args[1] == "clone"
      args.include?("-v") || args.include?("--verbose") ? args : args + ["--verbose"]
    else
      args
    end
  when "curl", "wget"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
  when "ldconfig"
    args.include?("-v") ? args : args + ["-v"]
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

# retry helper for network/package commands
def run_retry(attempts, delay_sec, *cmd, chdir: nil, interactive: false, mode: :priv)
  tries = 0
  loop do
    tries += 1
    ok = case mode
         when :human
           run_human_logged(*cmd, chdir: chdir, interactive: interactive)
         when :direct
           interactive ? run_interactive_logged(*cmd, chdir: chdir) : run_quiet_logged(*cmd, chdir: chdir)
         else
           run_priv_logged(*cmd, chdir: chdir, interactive: interactive)
         end
    return true if ok
    return false if tries >= attempts

    sleep(delay_sec)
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

# shared curses single-choice selector
def select_one_curses(options, title:, hint: "j/k or Up/Down: move | Enter: select | q: cancel")
  return nil if options.nil? || options.empty?

  cursor = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    width = [max_x - 4, 24].max
    list_start_y = 4

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr(title[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr(hint[0, width])

    options.each_with_index do |opt, idx|
      y = list_start_y + idx
      break if y >= max_y - 2

      label_txt = opt.is_a?(Hash) ? opt[:label].to_s : opt.to_s
      mark = (idx == cursor) ? "[*]" : "[ ]"
      line = "  #{mark} #{label_txt}".ljust(width)[0, width]
      win.setpos(y, 2)
      if idx == cursor && Curses.has_colors?
        win.attron(Curses::color_pair(1) | Curses::A_BOLD)
        win.addstr(line)
        win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
      else
        win.addstr(line)
      end
    end

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      cursor = (cursor - 1) % options.length
    when Curses::KEY_DOWN, "j", "J"
      cursor = (cursor + 1) % options.length
    when 10, 13, Curses::KEY_ENTER
      confirmed = true
      break
    when "q", "Q", 27
      confirmed = false
      break
    end
  end

  confirmed ? options[cursor] : nil
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

def confirm_curses(title:, yes_label: "Yes", no_label: "No")
  choice = if HAS_CURSES && File.readable?("/dev/tty")
             select_one_curses(
               [{ key: :yes, label: yes_label }, { key: :no, label: no_label }],
               title: title
             )
           else
             ans = ask_tty("#{title} [y/N]: ")&.strip&.downcase
             %w[y yes].include?(ans) ? { key: :yes } : { key: :no }
           end
  choice && choice[:key] == :yes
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
  ["debian", "smartctl"] => "smartmontools",
  ["debian", "e4defrag"] => "e2fsprogs",
  ["debian", "debugfs"] => "e2fsprogs",
  ["debian", "ntfsfix"] => "ntfs-3g",
  ["debian", "sqlite3"] => "sqlite3",
  ["debian", "fls"] => "sleuthkit",
  ["debian", "icat"] => "sleuthkit",
  ["debian", "winetricks"] => "winetricks",
  ["debian", "wine"] => "wine",
  ["debian", "wineboot"] => "wine",
  ["debian", "wl-copy"] => "wl-clipboard",
  ["debian", "xclip"] => "xclip",
  ["debian", "xsel"] => "xsel",
  ["debian", "python3"] => "python3",
  ["debian", "pip3"] => "python3-pip",
  ["debian", "pip"] => "python3-pip",
  ["arch", "pgrep"] => "procps-ng",
  ["arch", "fuser"] => "psmisc",
  ["arch", "curl"] => "curl",
  ["arch", "wget"] => "wget",
  ["arch", "gpg"] => "gnupg",
  ["arch", "lsb_release"] => "lsb-release",
  ["arch", "paccache"] => "pacman-contrib",
  ["arch", "logrotate"] => "logrotate",
  ["arch", "fstrim"] => "util-linux",
  ["arch", "smartctl"] => "smartmontools",
  ["arch", "e4defrag"] => "e2fsprogs",
  ["arch", "debugfs"] => "e2fsprogs",
  ["arch", "ntfsfix"] => "ntfs-3g",
  ["arch", "sqlite3"] => "sqlite",
  ["arch", "fls"] => "sleuthkit",
  ["arch", "icat"] => "sleuthkit",
  ["arch", "winetricks"] => "winetricks",
  ["arch", "wine"] => "wine",
  ["arch", "wineboot"] => "wine",
  ["arch", "wl-copy"] => "wl-clipboard",
  ["arch", "xclip"] => "xclip",
  ["arch", "xsel"] => "xsel",
  ["arch", "python3"] => "python",
  ["arch", "python"] => "python",
  ["arch", "pip3"] => "python-pip",
  ["arch", "pip"] => "python-pip",
  ["fedora", "pgrep"] => "procps-ng",
  ["fedora", "fuser"] => "psmisc",
  ["fedora", "curl"] => "curl",
  ["fedora", "wget"] => "wget",
  ["fedora", "gpg"] => "gnupg2",
  ["fedora", "lsb_release"] => "redhat-lsb-core",
  ["fedora", "logrotate"] => "logrotate",
  ["fedora", "fstrim"] => "util-linux",
  ["fedora", "smartctl"] => "smartmontools",
  ["fedora", "e4defrag"] => "e2fsprogs",
  ["fedora", "debugfs"] => "e2fsprogs",
  ["fedora", "ntfsfix"] => "ntfs-3g",
  ["fedora", "sqlite3"] => "sqlite",
  ["fedora", "fls"] => "sleuthkit",
  ["fedora", "icat"] => "sleuthkit",
  ["fedora", "winetricks"] => "winetricks",
  ["fedora", "wine"] => "wine",
  ["fedora", "wineboot"] => "wine",
  ["fedora", "wl-copy"] => "wl-clipboard",
  ["fedora", "xclip"] => "xclip",
  ["fedora", "xsel"] => "xsel",
  ["fedora", "python3"] => "python3",
  ["fedora", "pip3"] => "python3-pip",
  ["fedora", "pip"] => "python3-pip"
}.freeze

PYTHON_PKGS = {
  "debian" => %w[python3 python3-pip],
  "arch" => %w[python python-pip],
  "fedora" => %w[python3 python3-pip]
}.freeze

FS_PKG_MAP = {
  "debian" => {
    "ext4" => %w[e2fsprogs],
    "ntfs" => %w[ntfs-3g],
    "ntfs3" => %w[ntfs-3g],
    "vfat" => %w[dosfstools],
    "exfat" => %w[exfatprogs],
    "btrfs" => %w[btrfs-progs],
    "xfs" => %w[xfsprogs]
  },
  "arch" => {
    "ext4" => %w[e2fsprogs],
    "ntfs" => %w[ntfs-3g],
    "ntfs3" => %w[ntfs-3g],
    "vfat" => %w[dosfstools],
    "exfat" => %w[exfatprogs],
    "btrfs" => %w[btrfs-progs],
    "xfs" => %w[xfsprogs]
  },
  "fedora" => {
    "ext4" => %w[e2fsprogs],
    "ntfs" => %w[ntfs-3g],
    "ntfs3" => %w[ntfs-3g],
    "vfat" => %w[dosfstools],
    "exfat" => %w[exfatprogs],
    "btrfs" => %w[btrfs-progs],
    "xfs" => %w[xfsprogs]
  }
}.freeze

# install a helper command automatically if missing
def need_cmd(cmd, distro, pms)
  return true if which(cmd)
  return false if INSTALLED_CMDS[[distro, cmd]]

  pkg = PKG_MAP[[distro, cmd]]
  unless pkg
    warn_say "  No package mapping for '#{cmd}' on distro '#{distro}'."
    return false
  end

  INSTALLED_CMDS[[distro, cmd]] = true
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

# install one or more distro packages
def install_distro_packages(pkgs, distro, pms)
  list = Array(pkgs).map(&:to_s).map(&:strip).reject(&:empty?).uniq
  return true if list.empty?

  case distro
  when "debian"
    pms[:apt] && run_retry(2, 5, "apt-get", "update") && run_priv_logged("apt-get", "install", "-y", *list)
  when "arch"
    pms[:pacman] && run_priv_logged("pacman", "-S", "--noconfirm", "--needed", *list)
  when "fedora"
    pms[:dnf] && run_priv_logged("dnf", "install", "-y", *list)
  else
    false
  end
end

# ensure python and pip are installed for the detected distro
def ensure_python_available(distro, pms)
  py_cmd = %w[python3 python].find { |c| which(c) }
  pip_cmd = %w[pip3 pip].find { |c| which(c) }
  return [py_cmd, pip_cmd] if py_cmd && pip_cmd

  pkgs = PYTHON_PKGS[distro]
  unless pkgs
    warn_say "  No Python package mapping configured for distro '#{distro}'."
    return [py_cmd, pip_cmd]
  end

  say "  Installing Python/pip dependencies (#{pkgs.join(', ')}) for '#{distro}'..."
  install_distro_packages(pkgs, distro, pms)
  [%w[python3 python].find { |c| which(c) }, %w[pip3 pip].find { |c| which(c) }]
end

# block device discovery & SSD check
def discover_block_devices
  mounts_by_dev = {}
  if File.readable?("/proc/mounts")
    File.readlines("/proc/mounts", chomp: true).each do |line|
      parts = line.split
      next if parts.length < 3

      dev = parts[0]
      mp = parts[1].gsub(/\\040/, " ")
      fstype = parts[2]
      next unless dev.start_with?("/dev/")

      mounts_by_dev[dev] ||= []
      mounts_by_dev[dev] << { mountpoint: mp, fstype: fstype }
    end
  end

  entries = []
  if which("lsblk")
    out, st = Open3.capture2("lsblk", "-pnro", "NAME,TYPE,FSTYPE,MOUNTPOINT,SIZE,RM", err: File::NULL)
    if st.success?
      out.lines.each do |line|
        cols = line.strip.split(/\s+/, 6)
        next if cols.empty?

        dev = cols[0].to_s
        dev_type = cols[1].to_s
        fstype = cols[2].to_s
        mp = cols[3].to_s
        size = cols[4].to_s
        rm = cols[5].to_s

        if fstype.empty? && mounts_by_dev[dev] && !mounts_by_dev[dev].empty?
          fstype = mounts_by_dev[dev].first[:fstype].to_s
        end
        if mp.empty? && mounts_by_dev[dev] && !mounts_by_dev[dev].empty?
          mp = mounts_by_dev[dev].first[:mountpoint].to_s
        end

        entries << {
          device: dev,
          type: dev_type,
          fstype: fstype,
          mountpoint: mp,
          mounted: !mp.empty?,
          size: size,
          removable: rm == "1"
        }
      end
    end
  end

  entries
end

def base_block_device_name(dev_path)
  return nil if dev_path.to_s.empty?

  real = File.realpath(dev_path) rescue dev_path
  base = File.basename(real)
  return nil if base.empty?

  return base.sub(/p\d+\z/, "") if base.start_with?("nvme") && base.match?(/\Anvme\d+n\d+p\d+\z/)
  return base if Dir.exist?("/sys/block/#{base}")

  stripped = base.sub(/p?\d+\z/, "")
  return stripped if !stripped.empty? && Dir.exist?("/sys/block/#{stripped}")

  base
end

def ssd_or_non_rotational?(dev_path)
  base = base_block_device_name(dev_path)
  return true if base.nil? || base.start_with?("nvme")

  rot_path = "/sys/block/#{base}/queue/rotational"
  if File.readable?(rot_path)
    val = File.read(rot_path).strip
    return true if val == "0"
    return false if val == "1"
  end

  true
rescue StandardError
  true
end

def detected_filesystem_types(devices = discover_block_devices)
  devices.filter_map do |d|
    ft = d[:fstype].to_s.strip.downcase
    next if ft.empty? || %w[swap squashfs tmpfs devtmpfs proc sysfs cgroup2 overlay].include?(ft)

    ft
  end.uniq.sort
end

def maybe_install_detected_fs_packages(distro, pms)
  devices = discover_block_devices
  fs_types = detected_filesystem_types(devices)
  say "  Autodetected filesystem types: #{fs_types.empty? ? 'none' : fs_types.join(', ')}"
  return true if fs_types.empty?

  per_distro_map = FS_PKG_MAP[distro] || {}
  needed_pkgs = fs_types.flat_map { |ft| per_distro_map[ft] || [] }.uniq
  needed_pkgs << "smartmontools" unless which("smartctl")
  needed_pkgs = needed_pkgs.uniq
  return true if needed_pkgs.empty?

  ans = ask_tty("Install filesystem/disk packages for detected types (#{needed_pkgs.join(', ')})? [y/N]: ")&.strip&.downcase
  return true unless %w[y yes].include?(ans)

  install_distro_packages(needed_pkgs, distro, pms)
end

# curses drive/target picker with tty fallback
def select_disk_targets_curses(candidates, title:, hint:)
  return [] if candidates.empty?

  selected = Array.new(candidates.length, false)
  cursor = 0
  scroll_offset = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.init_pair(2, Curses::COLOR_GREEN, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    width = [max_x - 4, 24].max
    list_start_y = 4
    visible_rows = [max_y - list_start_y - 3, 1].max

    if cursor < scroll_offset
      scroll_offset = cursor
    elsif cursor >= scroll_offset + visible_rows
      scroll_offset = cursor - visible_rows + 1
    end
    max_scroll = [candidates.length - visible_rows, 0].max
    scroll_offset = scroll_offset.clamp(0, max_scroll)

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr(title[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("#{hint} | j/k: move | Space: toggle | a: all | n: none | Enter: run | q: cancel"[0, width])

    slice = candidates[scroll_offset, visible_rows] || []
    slice.each_with_index do |item, idx_off|
      idx = scroll_offset + idx_off
      y = list_start_y + idx_off
      mark = selected[idx] ? "[*]" : "[ ]"
      state_txt = item[:mounted] ? "mounted:#{item[:mountpoint]}" : "unmounted"
      fs_txt = item[:fstype].to_s.empty? ? item[:type].to_s : item[:fstype].to_s
      sz_txt = item[:size].to_s.empty? ? "" : " (#{item[:size]})"
      line = "  #{mark} #{item[:device]}#{sz_txt} [#{fs_txt}] #{state_txt}".ljust(width)[0, width]

      win.setpos(y, 2)
      if idx == cursor && Curses.has_colors?
        win.attron(Curses::color_pair(1) | Curses::A_BOLD)
        win.addstr(line)
        win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
      else
        win.attron(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
        win.addstr(line)
        win.attroff(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
      end
    end

    status_y = [list_start_y + slice.length + 1, max_y - 2].min
    win.setpos(status_y, 2)
    win.addstr("Selected: #{selected.count(true)}/#{candidates.length}")

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      cursor = (cursor - 1) % candidates.length
    when Curses::KEY_DOWN, "j", "J"
      cursor = (cursor + 1) % candidates.length
    when " "
      selected[cursor] = !selected[cursor]
    when "a", "A"
      selected.fill(true)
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

  confirmed ? candidates.each_with_index.filter_map { |item, i| item if selected[i] } : []
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

def select_disk_targets_fallback(candidates, title:)
  return [] if candidates.empty? || !File.readable?("/dev/tty")

  say "  #{title}:"
  candidates.each_with_index do |item, idx|
    state_txt = item[:mounted] ? "mounted on #{item[:mountpoint]}" : "unmounted"
    fs_txt = item[:fstype].to_s.empty? ? item[:type].to_s : item[:fstype].to_s
    sz_txt = item[:size].to_s.empty? ? "" : " (#{item[:size]})"
    say "    #{idx + 1}. #{item[:device]}#{sz_txt} [#{fs_txt}] - #{state_txt}"
  end

  raw = ask_tty("Select target numbers (e.g. 1,2), 'all', or 'q' to cancel: ")&.strip&.downcase
  return [] if raw.nil? || %w[q quit c cancel].include?(raw)
  return candidates if %w[a all].include?(raw)

  nums = raw.split(",").map(&:strip).reject(&:empty?)
  return [] if nums.empty? || !nums.all? { |n| n.match?(/\A\d+\z/) && n.to_i.between?(1, candidates.length) }

  nums.map { |n| candidates[n.to_i - 1] }.uniq
end

def select_disk_targets(candidates, title:, hint:)
  if candidates.empty?
    say "  No matching drives/volumes found for: #{title}."
    return []
  end

  if HAS_CURSES && File.readable?("/dev/tty")
    select_disk_targets_curses(candidates, title: title, hint: hint)
  else
    select_disk_targets_fallback(candidates, title: title)
  end
end

# disk actions
def do_smart_readouts(distro, pms)
  maybe_install_detected_fs_packages(distro, pms)
  return false unless need_cmd("smartctl", distro, pms)

  drives = discover_block_devices.select { |d| d[:type] == "disk" }
  chosen = select_disk_targets(drives, title: "SMART Readouts - Select Drives", hint: "Physical disks")
  return true if chosen.empty?

  all_ok = true
  chosen.each do |drv|
    say "  === SMART readout for #{drv[:device]} ==="
    all_ok = false unless run_priv_logged("smartctl", "-H", "-A", drv[:device]) || run_priv_logged("smartctl", "-a", drv[:device])
  end
  all_ok
end

def do_ext4_defrag(distro, pms)
  maybe_install_detected_fs_packages(distro, pms)
  return false unless need_cmd("e4defrag", distro, pms)

  targets = discover_block_devices.select { |d| d[:mounted] && d[:fstype].to_s.downcase == "ext4" && !d[:mountpoint].to_s.empty? }
  chosen = select_disk_targets(targets, title: "ext4 Defragmentation - Mounted ext4 Volumes Only", hint: "Mounted ext4")
  return true if chosen.empty?

  all_ok = true
  chosen.each do |vol|
    if ssd_or_non_rotational?(vol[:device])
      warn_say "  SSD / non-rotational drive detected for #{vol[:device]} (#{vol[:mountpoint]}); defragmenting SSDs adds write wear."
      override = ask_tty("Type DEFRAG SSD to override protection on #{vol[:mountpoint]}: ")&.strip
      unless override == "DEFRAG SSD"
        say "  Skipped SSD volume #{vol[:mountpoint]}."
        next
      end
    end

    say "  Defragmenting mounted ext4 #{vol[:device]} (#{vol[:mountpoint]})..."
    all_ok = false unless run_priv_logged("e4defrag", vol[:mountpoint])
  end
  all_ok
end

ERASURE_MODES = [
  { key: :zero,   label: "Zero fill (1 pass: 0x00)",               passes: [:zero] },
  { key: :random, label: "Random fill (1 pass: /dev/urandom)",     passes: [:random] },
  { key: :dod3,   label: "3-pass overwrite (0x00, 0xFF, random)",  passes: [:zero, :ones, :random] },
  { key: :dod7,   label: "7-pass overwrite (zeros, ones, random)", passes: [:zero, :ones, :random, :zero, :ones, :random, :random] }
].freeze

def select_erasure_method_curses(modes = ERASURE_MODES, ssd_warning: false)
  cursor = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.init_pair(3, Curses::COLOR_YELLOW, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  warn_msg = "WARNING: Non-rotational/SSD volume selected - overwriting free space adds SSD write wear."
  list_start_y = ssd_warning ? 5 : 4

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    width = [max_x - 4, 24].max

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr("Select Free Space Erasure Method"[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("j/k or Up/Down: move | Enter: confirm | q: cancel"[0, width])

    if ssd_warning
      win.setpos(3, 2)
      win.attron(Curses::A_BOLD)
      win.attron(Curses::color_pair(3)) if Curses.has_colors?
      win.addstr(warn_msg[0, width])
      win.attroff(Curses::color_pair(3)) if Curses.has_colors?
      win.attroff(Curses::A_BOLD)
    end

    modes.each_with_index do |m, idx|
      y = list_start_y + idx
      break if y >= max_y - 2
      mark = (idx == cursor) ? "[*]" : "[ ]"
      line = "  #{mark} #{m[:label]}".ljust(width)[0, width]
      win.setpos(y, 2)
      if idx == cursor && Curses.has_colors?
        win.attron(Curses::color_pair(1) | Curses::A_BOLD)
        win.addstr(line)
        win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
      else
        win.addstr(line)
      end
    end

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      cursor = (cursor - 1) % modes.length
    when Curses::KEY_DOWN, "j", "J"
      cursor = (cursor + 1) % modes.length
    when 10, 13, Curses::KEY_ENTER
      confirmed = true
      break
    when "q", "Q", 27
      confirmed = false
      break
    end
  end

  confirmed ? modes[cursor] : nil
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

def write_pass_to_file(pass_type, target_file)
  case pass_type
  when :zero
    run_priv_logged("dd", "if=/dev/zero", "of=#{target_file}", "bs=4M", "status=none")
  when :random
    run_priv_logged("dd", "if=/dev/urandom", "of=#{target_file}", "bs=4M", "status=none")
  when :ones
    cmd = "tr '\\000' '\\377' < /dev/zero | dd of=#{target_file.shellescape} bs=4M status=none"
    run_priv_logged("/bin/sh", "-c", cmd)
  else
    false
  end
end

def do_free_space_erasure(_distro = "other", _pms = {})
  targets = discover_block_devices.select { |d| d[:mounted] && !d[:mountpoint].to_s.empty? && d[:fstype].to_s.downcase != "swap" }
  chosen_vols = select_disk_targets(targets, title: "Free Space Erasure - Mounted Volumes Only", hint: "Mounted volumes")
  return true if chosen_vols.empty?

  has_ssd = chosen_vols.any? { |vol| ssd_or_non_rotational?(vol[:device]) }
  mode = if HAS_CURSES && File.readable?("/dev/tty")
           select_erasure_method_curses(ERASURE_MODES, ssd_warning: has_ssd)
         else
           select_one_curses(ERASURE_MODES, title: "Select Free Space Erasure Method")
         end
  if mode.nil?
    say "  Cancelled free space erasure."
    return true
  end

  confirm = ask_tty("Erase free space on #{chosen_vols.map { |c| c[:mountpoint] }.join(', ')} using '#{mode[:label]}'? [y/N]: ")&.strip&.downcase
  unless %w[y yes].include?(confirm)
    say "  Cancelled free space erasure."
    return true
  end

  all_ok = true
  chosen_vols.each do |vol|
    mp = vol[:mountpoint]
    work_file = File.join(mp, ".gem_ruby_erasure_#{Process.pid}.bin")
    say "  Erasing free space on #{vol[:device]} (#{mp}) via #{mode[:label]}..."

    pass_ok = true
    begin
      mode[:passes].each_with_index do |ptype, pass_idx|
        say "    Pass #{pass_idx + 1}/#{mode[:passes].length} (#{ptype})..."
        pass_ok = false unless write_pass_to_file(ptype, work_file)
        pass_ok = false unless run_priv_logged("rm", "-f", work_file)
      end
    ensure
      run_priv_logged("rm", "-f", work_file)
      run_quiet_logged("sync")
    end

    all_ok = false unless pass_ok
  end
  all_ok
end

def do_ntfsfix_unmounted(distro, pms)
  maybe_install_detected_fs_packages(distro, pms)
  return false unless need_cmd("ntfsfix", distro, pms)

  targets = discover_block_devices.select do |d|
    !d[:mounted] && %w[ntfs ntfs3].include?(d[:fstype].to_s.downcase)
  end
  chosen = select_disk_targets(targets, title: "ntfsfix -bd - Unmounted NTFS Drives Only", hint: "Unmounted NTFS")
  return true if chosen.empty?

  all_ok = true
  chosen.each do |part|
    say "  Running ntfsfix -bd on unmounted #{part[:device]}..."
    all_ok = false unless run_priv_logged("ntfsfix", "-bd", part[:device])
  end
  all_ok
end

# deleted file scan with auto-saved list, delete, and restore
def do_deleted_file_scan(distro = "other", pms = {})
  unless which("fls") || which("debugfs")
    need_cmd("fls", distro, pms) || need_cmd("debugfs", distro, pms)
  end

  candidates = discover_block_devices.select { |d| !d[:device].to_s.empty? }
  chosen = select_disk_targets(candidates, title: "Deleted File Free-Space Scan", hint: "Select block devices/volumes")
  return true if chosen.empty?

  action_choice = select_one_curses(
    [
      { key: :save_only, label: "Scan & auto-save found deleted files list only" },
      { key: :delete,    label: "Scan, auto-save list, and delete/wipe found entries" },
      { key: :restore,   label: "Scan, auto-save list, and restore/recover found files" }
    ],
    title: "Action for Found Deleted Files"
  ) || { key: :save_only }

  if action_choice[:key] == :restore && !which("icat")
    need_cmd("icat", distro, pms)
  end

  ensure_dir_for_service_user(LOGS_DIR)
  ensure_dir_for_service_user(BACKUP_DIR)
  list_file = File.join(LOGS_DIR, "deleted_files_#{RUN_STAMP}.txt")
  restore_root = File.join(BACKUP_DIR, "recovered_files_#{RUN_STAMP}")

  all_ok = true
  chosen.each do |tgt|
    dev = tgt[:device]
    say "  Scanning #{dev} for deleted files..."
    findings = []

    if which("fls")
      out, st = Open3.capture2(*priv_cmd("fls", "-r", "-d", dev), err: File::NULL)
      if st.success?
        out.lines.each do |line|
          findings << { target: dev, raw: line.strip, inode: line[/\*\s+[^:]+:\s*([0-9]+):/, 1] }
        end
      end
    elsif which("debugfs") && tgt[:fstype].to_s.downcase == "ext4"
      out, st = Open3.capture2(*priv_cmd("debugfs", "-R", "lsdel", dev), err: File::NULL)
      if st.success?
        out.lines.drop(1).each do |line|
          next if line.strip.empty?

          cols = line.strip.split(/\s+/)
          findings << { target: dev, raw: line.strip, inode: cols.first }
        end
      end
    end

    File.open(list_file, "a") do |f|
      f.puts "=== Target: #{dev} (fstype=#{tgt[:fstype]}, mount=#{tgt[:mountpoint]}) ==="
      if findings.empty?
        f.puts "(No deleted entries returned or scanner tool unavailable for this filesystem)"
      else
        findings.each { |item| f.puts item[:raw] }
      end
      f.puts ""
    end

    say "  Auto-saved deleted files list for #{dev} -> #{list_file} (#{findings.length} entry/entries)."

    case action_choice[:key]
    when :restore
      if which("icat") && !findings.empty?
        target_rec_dir = File.join(restore_root, File.basename(dev))
        FileUtils.mkdir_p(target_rec_dir)
        findings.each_with_index do |item, i|
          next if item[:inode].to_s.empty?

          out_path = File.join(target_rec_dir, "inode_#{item[:inode]}_#{i}.bin")
          cmd = "#{priv_cmd('icat', dev, item[:inode]).map(&:shellescape).join(' ')} > #{out_path.shellescape} 2>/dev/null || true"
          run_priv_logged("/bin/sh", "-c", cmd)
        end
        say "  Restored candidate files to #{target_rec_dir}."
      else
        say "  No recoverable inodes or icat unavailable; list saved at #{list_file}."
      end
    when :delete
      if confirm_curses(
        title: "Delete/wipe found deleted-file entries/free space on #{dev}?",
        yes_label: "Confirm delete/wipe",
        no_label: "Skip"
      )
        if !tgt[:mountpoint].to_s.empty? && tgt[:fstype].to_s.downcase != "swap"
          zero_tmp = File.join(tgt[:mountpoint], ".gem_ruby_del_wipe_#{Process.pid}.bin")
          begin
            run_priv_logged("dd", "if=/dev/zero", "of=#{zero_tmp}", "bs=4M", "status=none")
          ensure
            run_priv_logged("rm", "-f", zero_tmp)
            run_quiet_logged("sync")
          end
        end
        say "  Completed deletion/wipe pass for #{dev}."
      end
    end
  end

  all_ok
end

# pip updater (user / system / both) with auto-install of python/pip
def prompt_pip_scope
  choice = select_one_curses(
    [
      { key: :user,   label: "User-wide (--user)" },
      { key: :system, label: "System-wide" },
      { key: :both,   label: "Both (user + system)" }
    ],
    title: "Select pip Update Scope"
  )
  choice ? choice[:key] : nil
end

def outdated_pip_packages(pip_cmd, scope)
  args = [pip_cmd, "list", "--outdated", "--format=json"]
  args << "--user" if scope == :user

  out, st = if scope == :user
              Open3.capture2(*args, err: File::NULL)
            else
              Open3.capture2(*priv_cmd(*args), err: File::NULL)
            end
  return [] unless st.success? && !out.to_s.strip.empty?

  JSON.parse(out).filter_map { |row| row["name"].to_s.strip }.reject(&:empty?).uniq
rescue StandardError
  []
end

def update_pip_for_scope(pip_cmd, scope)
  say "  Checking outdated pip packages (#{scope})..."
  pkgs = outdated_pip_packages(pip_cmd, scope)
  if pkgs.empty?
    say "  No outdated #{scope} pip packages found."
    return true
  end

  say "  Upgrading #{pkgs.length} #{scope} pip package(s): #{pkgs.join(', ')}..."
  if scope == :user
    run_retry(2, 5, pip_cmd, "install", "--user", "-U", *pkgs, mode: :human)
  else
    run_retry(2, 5, pip_cmd, "install", "-U", *pkgs, mode: :priv) ||
      run_retry(2, 5, pip_cmd, "install", "--break-system-packages", "-U", *pkgs, mode: :priv)
  end
end

def do_pip_updates(distro, pms)
  _, pip_cmd = ensure_python_available(distro, pms)
  pip_cmd ||= %w[pip3 pip].find { |c| which(c) }
  unless pip_cmd
    warn_say "  pip unavailable; skipping pip updates."
    return false
  end

  scope = prompt_pip_scope
  return true if scope.nil?

  case scope
  when :user
    update_pip_for_scope(pip_cmd, :user)
  when :system
    update_pip_for_scope(pip_cmd, :system)
  when :both
    u_ok = update_pip_for_scope(pip_cmd, :user)
    s_ok = update_pip_for_scope(pip_cmd, :system)
    u_ok && s_ok
  else
    false
  end
end

# browser profile discovery & curses picker (firefox, chrome, chromium, brave, edge)
BROWSER_SPECS = [
  { name: "Firefox", cache_root: ->(h) { File.join(h, ".cache", "mozilla", "firefox") }, profile_root: ->(h) { File.join(h, ".mozilla", "firefox") } },
  { name: "Google Chrome", cache_root: ->(h) { File.join(h, ".cache", "google-chrome") }, profile_root: ->(h) { File.join(h, ".config", "google-chrome") } },
  { name: "Chromium", cache_root: ->(h) { File.join(h, ".cache", "chromium") }, profile_root: ->(h) { File.join(h, ".config", "chromium") } },
  { name: "Brave", cache_root: ->(h) { File.join(h, ".cache", "BraveSoftware", "Brave-Browser") }, profile_root: ->(h) { File.join(h, ".config", "BraveSoftware", "Brave-Browser") } },
  { name: "Microsoft Edge", cache_root: ->(h) { File.join(h, ".cache", "microsoft-edge") }, profile_root: ->(h) { File.join(h, ".config", "microsoft-edge") } }
].freeze

EXCLUDED_BROWSER_DIRS = [
  "Crash Reports",
  "ShaderCache",
  "GrShaderCache",
  "System Profile",
  "Guest Profile",
  "Safe Browsing",
  "WidevineCdm"
].freeze

def discover_browser_profiles(home)
  profiles = []
  BROWSER_SPECS.each do |spec|
    p_root = spec[:profile_root].call(home)
    c_root = spec[:cache_root].call(home)
    next unless Dir.exist?(p_root)

    candidates = Dir.children(p_root)
                    .map { |entry| [entry, File.join(p_root, entry)] }
                    .select do |entry, full_path|
                      next false unless File.directory?(full_path)
                      next false if EXCLUDED_BROWSER_DIRS.include?(entry) || entry.start_with?("MEI_")

                      if spec[:name] == "Firefox"
                        entry.include?(".") || File.exist?(File.join(full_path, "places.sqlite"))
                      else
                        entry == "Default" || entry.start_with?("Profile ") || File.exist?(File.join(full_path, "History")) || File.exist?(File.join(full_path, "Preferences"))
                      end
                    end

    candidates.sort_by { |entry, _| entry }.each do |entry, full_path|
      cache_dir = if Dir.exist?(c_root) && Dir.exist?(File.join(c_root, entry))
                    File.join(c_root, entry)
                  elsif Dir.exist?(c_root)
                    c_root
                  end

      profiles << {
        browser: spec[:name],
        profile_name: entry,
        profile_dir: full_path,
        cache_dir: cache_dir
      }
    end
  end
  profiles
end

def select_browser_profiles_curses(profiles)
  return [] if profiles.empty?

  selected = Array.new(profiles.length, true)
  cursor = 0
  scroll_offset = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.init_pair(2, Curses::COLOR_GREEN, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    width = [max_x - 4, 24].max
    list_start_y = 4
    visible_rows = [max_y - list_start_y - 3, 1].max

    if cursor < scroll_offset
      scroll_offset = cursor
    elsif cursor >= scroll_offset + visible_rows
      scroll_offset = cursor - visible_rows + 1
    end
    max_scroll = [profiles.length - visible_rows, 0].max
    scroll_offset = scroll_offset.clamp(0, max_scroll)

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr("Select Browser Profiles (Close browsers first)"[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("j/k: move | Space: toggle | a: all | n: none | Enter: confirm | q: cancel"[0, width])

    slice = profiles[scroll_offset, visible_rows] || []
    slice.each_with_index do |prof, idx_off|
      idx = scroll_offset + idx_off
      y = list_start_y + idx_off
      mark = selected[idx] ? "[*]" : "[ ]"
      label = "  #{mark} [#{prof[:browser]}] #{prof[:profile_name]}".ljust(width)[0, width]
      win.setpos(y, 2)
      if idx == cursor && Curses.has_colors?
        win.attron(Curses::color_pair(1) | Curses::A_BOLD)
        win.addstr(label)
        win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
      else
        win.attron(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
        win.addstr(label)
        win.attroff(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
      end
    end

    status_y = [list_start_y + slice.length + 1, max_y - 2].min
    win.setpos(status_y, 2)
    win.addstr("Selected profiles: #{selected.count(true)}/#{profiles.length}")

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      cursor = (cursor - 1) % profiles.length
    when Curses::KEY_DOWN, "j", "J"
      cursor = (cursor + 1) % profiles.length
    when " "
      selected[cursor] = !selected[cursor]
    when "a", "A"
      selected.fill(true)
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

  confirmed ? profiles.each_with_index.filter_map { |p, i| p if selected[i] } : nil
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

# startup audit curses menu
def discover_startup_entries(home)
  dirs = [File.join(home, ".config", "autostart"), "/etc/xdg/autostart"].select { |d| Dir.exist?(d) }
  entries = []
  dirs.each do |dir|
    Dir.glob(File.join(dir, "*.desktop")).sort.each do |path|
      next unless File.file?(path)

      name = File.basename(path, ".desktop")
      exec_cmd = ""
      hidden = false
      File.readlines(path, chomp: true).each do |line|
        if line.start_with?("Name=") && name == File.basename(path, ".desktop")
          name = line.split("=", 2)[1].to_s.strip
        elsif line.start_with?("Exec=")
          exec_cmd = line.split("=", 2)[1].to_s.strip
        elsif line.strip.casecmp?("Hidden=true")
          hidden = true
        end
      end
      entries << { path: path, name: name, exec: exec_cmd, currently_hidden: hidden, scope: path.start_with?(home) ? "user" : "system" }
    end
  end
  entries
end

def select_startup_to_disable_curses(entries)
  return [] if entries.empty?

  selected = Array.new(entries.length, false)
  cursor = 0
  scroll_offset = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.init_pair(2, Curses::COLOR_RED, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    width = [max_x - 4, 24].max
    list_start_y = 4
    visible_rows = [max_y - list_start_y - 3, 1].max

    if cursor < scroll_offset
      scroll_offset = cursor
    elsif cursor >= scroll_offset + visible_rows
      scroll_offset = cursor - visible_rows + 1
    end
    max_scroll = [entries.length - visible_rows, 0].max
    scroll_offset = scroll_offset.clamp(0, max_scroll)

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr("Startup Audit - Select items to DISABLE (Hidden=true)"[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("j/k: move | Space: mark disable | n: clear | Enter: apply | q: cancel"[0, width])

    slice = entries[scroll_offset, visible_rows] || []
    slice.each_with_index do |ent, idx_off|
      idx = scroll_offset + idx_off
      y = list_start_y + idx_off
      mark = selected[idx] ? "[X]" : "[ ]"
      st_tag = ent[:currently_hidden] ? "(already disabled)" : "(#{ent[:scope]})"
      line = "  #{mark} #{ent[:name]} #{st_tag} - #{ent[:exec]}".ljust(width)[0, width]
      win.setpos(y, 2)
      if idx == cursor && Curses.has_colors?
        win.attron(Curses::color_pair(1) | Curses::A_BOLD)
        win.addstr(line)
        win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
      else
        win.attron(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
        win.addstr(line)
        win.attroff(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
      end
    end

    status_y = [list_start_y + slice.length + 1, max_y - 2].min
    win.setpos(status_y, 2)
    win.addstr("Marked to disable: #{selected.count(true)}/#{entries.length}")

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      cursor = (cursor - 1) % entries.length
    when Curses::KEY_DOWN, "j", "J"
      cursor = (cursor + 1) % entries.length
    when " "
      selected[cursor] = !selected[cursor]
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

  confirmed ? entries.each_with_index.filter_map { |e, i| e if selected[i] } : nil
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

def disable_startup_entry(entry, home)
  user_autostart = File.join(home, ".config", "autostart")
  target_path = entry[:path].start_with?(user_autostart) ? entry[:path] : File.join(user_autostart, File.basename(entry[:path]))
  FileUtils.mkdir_p(user_autostart)
  backup_config_file(target_path) if File.exist?(target_path)

  lines = if File.exist?(target_path)
            File.readlines(target_path, chomp: true)
          elsif File.readable?(entry[:path])
            File.readlines(entry[:path], chomp: true)
          else
            ["[Desktop Entry]", "Type=Application", "Name=#{entry[:name]}"]
          end

  replaced = false
  updated = lines.map do |l|
    if l.strip.start_with?("Hidden=")
      replaced = true
      "Hidden=true"
    else
      l
    end
  end
  updated << "Hidden=true" unless replaced
  File.write(target_path, "#{updated.join("\n")}\n")
  true
rescue StandardError
  false
end

def find_broken_desktop_shortcuts(home)
  dirs = [File.join(home, "Desktop"), File.join(home, ".local", "share", "applications")].select { |d| Dir.exist?(d) }
  broken = []
  dirs.each do |dir|
    Dir.glob(File.join(dir, "**", "*.desktop")).each do |path|
      next unless File.file?(path)

      exec_val = nil
      icon_val = nil
      File.readlines(path, chomp: true).each do |line|
        exec_val = line.split("=", 2)[1].to_s.strip if line.start_with?("Exec=") && exec_val.nil?
        icon_val = line.split("=", 2)[1].to_s.strip if line.start_with?("Icon=") && icon_val.nil?
      end
      exec_bin = exec_val.to_s.shellsplit.reject { |tok| tok.start_with?("%") || tok.include?("=") }.first rescue nil
      bad_exec = !exec_bin.nil? && !exec_bin.empty? && !which(exec_bin) && !(exec_bin.start_with?("/") && File.executable?(exec_bin))
      bad_icon = !icon_val.nil? && icon_val.start_with?("/") && !File.exist?(icon_val)
      broken << path if bad_exec || bad_icon
    end
  end
  broken.uniq
end

def find_broken_symlinks(home)
  roots = [File.join(home, "Desktop"), File.join(home, ".local", "bin"), File.join(home, ".config"), File.join(home, ".local", "share")].select { |d| Dir.exist?(d) }
  broken = []
  roots.each do |root|
    Dir.glob(File.join(root, "**", "*")).each do |p|
      next unless File.symlink?(p)
      next if File.exist?(p)

      broken << p
    end
  end
  broken.uniq
end

def protected_empty_dir?(dir_path, home)
  protected_roots = [
    File.join(home, ".cache", "mozilla"),
    File.join(home, ".cache", "google-chrome"),
    File.join(home, ".cache", "chromium"),
    File.join(home, ".cache", "BraveSoftware"),
    File.join(home, ".cache", "microsoft-edge"),
    File.join(home, ".cache", "thumbnails")
  ]
  protected_roots.any? { |pr| dir_path == pr || dir_path.start_with?("#{pr}/") }
end

def remove_empty_directories(home)
  roots = [File.join(home, ".cache"), File.join(home, ".local", "state")].select { |d| Dir.exist?(d) }
  removed = 0
  roots.each do |root|
    all_dirs = Dir.glob(File.join(root, "**", "*")).select { |p| Dir.exist?(p) && !File.symlink?(p) }
    all_dirs.sort_by { |p| -p.length }.each do |d|
      next if protected_empty_dir?(d, home)

      if Dir.empty?(d)
        FileUtils.rmdir(d)
        removed += 1
      end
    end
  end
  removed
end

def clear_clipboard(distro, pms)
  cleared = false
  if wayland_session? && need_cmd("wl-copy", distro, pms)
    cleared = run_human_logged("wl-copy", "--clear")
  end
  unless cleared
    if need_cmd("xclip", distro, pms)
      cleared = run_human_logged("/bin/sh", "-c", "printf '' | xclip -selection clipboard")
    elsif need_cmd("xsel", distro, pms)
      cleared = run_human_logged("xsel", "-bc")
    end
  end
  cleared
end

BLEACHBIT_ITEMS = [
  { id: :browser_cache, label: "Browser cache (selected profiles: Firefox/Chrome/Chromium/Brave/Edge)", default_selected: true },
  { id: :browser_sqlite_vacuum, label: "Browser SQLite VACUUM (selected profiles)", default_selected: true },
  { id: :user_trash, label: "User Trash (~/.local/share/Trash)", default_selected: true },
  { id: :clipboard_clear, label: "Clipboard cleaner (Wayland & X11)", default_selected: false },
  { id: :flatpak_app_cache, label: "Flatpak app cache (~/.var/app/*/cache)", default_selected: false },
  { id: :startup_apps_audit, label: "Startup apps/autostart audit (curses disable menu)", default_selected: false },
  { id: :broken_desktop_shortcuts, label: "Broken .desktop shortcuts scanner & cleanup", default_selected: false },
  { id: :broken_symlinks, label: "Broken symlinks scanner & cleanup", default_selected: false },
  { id: :recent_docs, label: "Recent documents list (~/.local/share/recently-used.xbel)", default_selected: false },
  { id: :non_browser_cache, label: "General ~/.cache (excluding browsers & thumbnails)", default_selected: false },
  { id: :user_logs_and_temp, label: "User logs, crash dumps & temp files", default_selected: false },
  { id: :empty_dirs, label: "Cleanup empty directories in user cache/state", default_selected: false }
].freeze

def select_bleachbit_curses(items = BLEACHBIT_ITEMS)
  selected = items.map { |it| it[:default_selected] == true }
  cursor = 0
  scroll_offset = 0
  confirmed = false

  Curses.init_screen
  Curses.start_color if Curses.has_colors?
  Curses.init_pair(1, Curses::COLOR_BLACK, Curses::COLOR_CYAN) if Curses.has_colors?
  Curses.init_pair(2, Curses::COLOR_GREEN, Curses::COLOR_BLACK) if Curses.has_colors?
  Curses.cbreak
  Curses.noecho
  Curses.curs_set(0)

  win = Curses::Window.new(0, 0, 0, 0)
  win.keypad(true)

  loop do
    win.clear
    max_y = win.maxy
    max_x = win.maxx
    width = [max_x - 4, 24].max
    list_start_y = 4
    visible_rows = [max_y - list_start_y - 3, 1].max

    if cursor < scroll_offset
      scroll_offset = cursor
    elsif cursor >= scroll_offset + visible_rows
      scroll_offset = cursor - visible_rows + 1
    end
    max_scroll = [items.length - visible_rows, 0].max
    scroll_offset = scroll_offset.clamp(0, max_scroll)

    win.attron(Curses::A_BOLD)
    win.setpos(1, 2)
    win.addstr("BleachBit / CCleaner-Style Cleanup (curses)"[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("j/k: move | Space: toggle | a: all | n: none | Enter: run | q: cancel"[0, width])

    slice = items[scroll_offset, visible_rows] || []
    slice.each_with_index do |item, idx_off|
      idx = scroll_offset + idx_off
      y = list_start_y + idx_off
      mark = selected[idx] ? "[*]" : "[ ]"
      line = "  #{mark} #{item[:label]}".ljust(width)[0, width]
      win.setpos(y, 2)
      if idx == cursor && Curses.has_colors?
        win.attron(Curses::color_pair(1) | Curses::A_BOLD)
        win.addstr(line)
        win.attroff(Curses::color_pair(1) | Curses::A_BOLD)
      else
        win.attron(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
        win.addstr(line)
        win.attroff(Curses::color_pair(2)) if selected[idx] && Curses.has_colors?
      end
    end

    status_y = [list_start_y + slice.length + 1, max_y - 2].min
    win.setpos(status_y, 2)
    win.addstr("Selected: #{selected.count(true)}/#{items.length}")

    win.refresh
    ch = win.getch

    case ch
    when Curses::KEY_UP, "k", "K"
      cursor = (cursor - 1) % items.length
    when Curses::KEY_DOWN, "j", "J"
      cursor = (cursor + 1) % items.length
    when " "
      selected[cursor] = !selected[cursor]
    when "a", "A"
      selected.fill(true)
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

  confirmed ? items.each_with_index.filter_map { |it, i| it[:id] if selected[i] } : nil
ensure
  Curses.close_screen if HAS_CURSES && !Curses.closed?
end

def do_bleachbit_cleanup(distro = "other", pms = {})
  home = caller_home_dir.to_s
  return false if home.empty? || !Dir.exist?(home)

  chosen_ids = select_bleachbit_curses(BLEACHBIT_ITEMS)
  return true if chosen_ids.nil? || chosen_ids.empty?

  chosen_profiles = nil
  if chosen_ids.include?(:browser_cache) || chosen_ids.include?(:browser_sqlite_vacuum)
    all_profs = discover_browser_profiles(home)
    chosen_profiles = all_profs.empty? ? [] : (select_browser_profiles_curses(all_profs) || [])
  end

  if chosen_ids.include?(:browser_sqlite_vacuum)
    need_cmd("sqlite3", distro, pms)
  end

  all_ok = true
  chosen_ids.each do |id|
    case id
    when :browser_cache
      (chosen_profiles || []).each do |prof|
        cdir = prof[:cache_dir]
        next unless cdir && Dir.exist?(cdir)

        say "  Clearing cache for [#{prof[:browser]}] #{prof[:profile_name]}..."
        all_ok = false unless run_human_logged("/bin/sh", "-c", "find #{cdir.shellescape} -mindepth 1 -maxdepth 4 -exec rm -rf {} +")
      end
    when :browser_sqlite_vacuum
      if which("sqlite3") && chosen_profiles && !chosen_profiles.empty?
        dbs = chosen_profiles.flat_map { |p| Dir.glob(File.join(p[:profile_dir], "**", "*.sqlite")) }.select { |f| File.file?(f) }.uniq
        dbs.each { |db| run_human_logged("sqlite3", db, "VACUUM;") }
      end
    when :user_trash
      trash_dir = File.join(home, ".local", "share", "Trash")
      if Dir.exist?(trash_dir)
        all_ok = false unless run_human_logged("/bin/sh", "-c", "rm -rf #{File.join(trash_dir, 'files').shellescape}/* #{File.join(trash_dir, 'info').shellescape}/* #{File.join(trash_dir, 'expunged').shellescape}/* 2>/dev/null || true")
      end
    when :clipboard_clear
      clear_clipboard(distro, pms)
    when :flatpak_app_cache
      Dir.glob(File.join(home, ".var", "app", "*", "cache")).each do |cdir|
        next unless Dir.exist?(cdir)

        all_ok = false unless run_human_logged("/bin/sh", "-c", "rm -rf #{cdir.shellescape}/* 2>/dev/null || true")
      end
    when :startup_apps_audit
      entries = discover_startup_entries(home)
      to_disable = select_startup_to_disable_curses(entries)
      (to_disable || []).each { |ent| all_ok = false unless disable_startup_entry(ent, home) }
    when :broken_desktop_shortcuts
      find_broken_desktop_shortcuts(home).each { |p| all_ok = false unless run_human_logged("rm", "-f", p) }
    when :broken_symlinks
      find_broken_symlinks(home).each { |p| all_ok = false unless run_human_logged("rm", "-f", p) }
    when :recent_docs
      recent_file = File.join(home, ".local", "share", "recently-used.xbel")
      all_ok = false unless run_human_logged("rm", "-f", recent_file) if File.exist?(recent_file)
    when :non_browser_cache
      cache_root = File.join(home, ".cache")
      if Dir.exist?(cache_root)
        cmd = "for entry in #{cache_root.shellescape}/*; do [ -e \"$entry\" ] || continue; bn=$(basename \"$entry\"); case \"$bn\" in mozilla|google-chrome|chromium|BraveSoftware|microsoft-edge|thumbnails) continue ;; esac; rm -rf \"$entry\"; done"
        all_ok = false unless run_human_logged("/bin/sh", "-c", cmd)
      end
    when :user_logs_and_temp
      user_name = target_non_root_user || current_uid_name
      targets = Dir.glob(File.join(home, ".local", "state", "**", "*.log")) +
                Dir.glob(File.join(home, ".local", "share", "CrashReports", "**", "*")) +
                Dir.glob(File.join(home, ".cache", "abrt", "**", "*"))
      if user_name && !user_name.empty?
        pw = Etc.getpwnam(user_name) rescue nil
        if pw
          Dir.glob("/tmp/*").each do |p|
            st = File.lstat(p) rescue nil
            targets << p if st && st.uid == pw.uid && !File.basename(p).start_with?("gem_ruby")
          end
        end
      end
      targets.select { |p| File.exist?(p) }.uniq.each { |t| all_ok = false unless run_human_logged("rm", "-rf", t) }
    when :empty_dirs
      removed = remove_empty_directories(home)
      say "  Removed #{removed} empty directory(ies)."
    end
  end

  all_ok
end

# wine & winetricks functions with auto-install
def detect_wine_verbs(wineprefix)
  verbs = []
  log_file = File.join(wineprefix, "winetricks.log")
  verbs.concat(File.readlines(log_file, chomp: true).map(&:strip).reject(&:empty?)) if File.readable?(log_file)
  if which("winetricks") && Dir.exist?(wineprefix)
    out, st = Open3.capture2({ "WINEPREFIX" => wineprefix }, "winetricks", "list-installed", err: File::NULL)
    if st.success?
      out.lines.each do |line|
        tok = line.strip.split(/\s+/).first.to_s
        verbs << tok unless tok.empty? || tok.end_with?(":")
      end
    end
  end
  verbs.uniq
end

def do_winetricks_self_update(distro = "other", pms = {})
  return false unless need_cmd("winetricks", distro, pms)
  return true unless confirm_curses(title: "Run 'sudo winetricks --self-update'?", yes_label: "Update winetricks", no_label: "Cancel")

  run_priv_logged("winetricks", "--self-update")
end

def do_wine_wipe_and_reinstall_verbs(distro = "other", pms = {})
  home = caller_home_dir.to_s
  wineprefix = File.join(home, ".wine")
  return true unless Dir.exist?(wineprefix)
  return true unless confirm_curses(title: "Wipe #{wineprefix} and silently reinstall its verbs?", yes_label: "Wipe & reinstall verbs", no_label: "Cancel")

  need_cmd("winetricks", distro, pms)
  need_cmd("wineboot", distro, pms)

  verbs = detect_wine_verbs(wineprefix)
  wlog = File.join(wineprefix, "winetricks.log")
  backup_config_file(wlog) if File.exist?(wlog)
  return false unless run_human_logged("rm", "-rf", wineprefix)

  run_human_logged("WINEPREFIX=#{wineprefix.shellescape} WINEDEBUG=-all wineboot -u") if which("wineboot")
  return true if verbs.empty?
  return false unless which("winetricks")

  run_human_logged("WINEPREFIX=#{wineprefix.shellescape} WINEDEBUG=-all winetricks -q -unattended #{verbs.map(&:shellescape).join(' ')}")
end

def do_wine_wipe_only
  home = caller_home_dir.to_s
  wineprefix = File.join(home, ".wine")
  return true unless Dir.exist?(wineprefix)
  return true unless confirm_curses(title: "PERMANENTLY WIPE #{wineprefix} (no verb retention)?", yes_label: "Yes, wipe completely", no_label: "Cancel")

  run_human_logged("rm", "-rf", wineprefix)
end

# standard maintenance functions
def do_pkg_updates(distro, pms, is_mint = false)
  case distro
  when "debian"
    return false unless pms[:apt]

    run_priv_logged("dpkg", "--configure", "-a") if pms[:dpkg]
    return false unless run_retry(3, 5, "apt-get", "update") && run_retry(2, 5, "apt-get", "-f", "install", "-y")

    run_interactive_logged(*priv_cmd("apt-get", "dist-upgrade", "--autoremove", "--purge"))
  when "arch"
    return false unless pms[:pacman]

    run_retry(3, 5, "pacman", "-Syu", "--noconfirm")
  when "fedora"
    return false unless pms[:dnf]

    run_retry(3, 5, "dnf", "upgrade", "-y", "--refresh") && run_priv_logged("dnf", "autoremove", "-y")
  else
    true
  end
end

def do_cache_cleanup(distro, pms)
  case distro
  when "debian"
    pms[:apt] ? (run_priv_logged("apt-get", "autoclean", "-y") && run_priv_logged("apt-get", "clean")) : true
  when "arch"
    pms[:pacman] ? (need_cmd("paccache", distro, pms) ? run_priv_logged("paccache", "-rk2") : run_priv_logged("pacman", "-Sc", "--noconfirm")) : true
  when "fedora"
    pms[:dnf] ? run_priv_logged("dnf", "clean", "all") : true
  else
    true
  end
end

def do_filesystem_trim(distro, pms)
  need_cmd("fstrim", distro, pms) ? (run_priv_logged("fstrim", "-av") || run_priv_logged("fstrim", "/")) : true
end

def do_git_repos_update
  build_dir = File.join(caller_home_dir, "build")
  return true unless Dir.exist?(build_dir)

  all_ok = true
  Dir.children(build_dir).sort.each do |name|
    path = File.join(build_dir, name)
    next unless File.directory?(path) && File.exist?(File.join(path, ".git"))

    all_ok = false unless run_retry(2, 3, "git", "pull", chdir: path, mode: :human)
  end
  all_ok
end

def do_thumbnail_cleanup
  thumbs = File.join(caller_home_dir.to_s, ".cache", "thumbnails")
  return true unless Dir.exist?(thumbs)

  run_human_logged("find", thumbs, "-mindepth", "1", "-maxdepth", "2", "-exec", "rm", "-rf", "{}", "+")
end

BASH_HISTORY_MODES = [
  { key: :alphabetical, label: "Alphabetical unique sort (sort -u)" },
  { key: :chronological, label: "Chronological order with deduplication (awk '!seen[$0]++')" }
].freeze

def select_bash_history_mode
  if HAS_CURSES && File.readable?("/dev/tty")
    choice = select_one_curses(BASH_HISTORY_MODES, title: "Select Bash History Sort Order")
    return choice ? choice[:key] : nil
  end

  return :alphabetical unless File.readable?("/dev/tty")

  say "  Select bash history sort order:"
  say "    1. Alphabetical unique sort (sort -u)"
  say "    2. Chronological order with deduplication"
  raw = ask_tty("Choice [1/2/q]: ")&.strip&.downcase
  case raw
  when "1", "a", "alpha", "alphabetical" then :alphabetical
  when "2", "c", "chrono", "chronological" then :chronological
  when "q", "quit", "cancel" then nil
  else :alphabetical
  end
end

def do_bash_history_sort
  hist = File.join(caller_home_dir.to_s, ".bash_history")
  return true unless File.exist?(hist)

  mode = select_bash_history_mode
  if mode.nil?
    say "  Cancelled bash history sort."
    return true
  end

  backup_config_file(hist)
  filter_cmd = case mode
               when :chronological
                 "awk '!seen[$0]++' #{hist.shellescape}"
               else
                 "sort -u #{hist.shellescape}"
               end

  say "  Sorting #{hist} (#{mode})..."
  run_human_logged("/bin/sh", "-c", "tmp=$(mktemp) && #{filter_cmd} > \"$tmp\" && mv \"$tmp\" #{hist.shellescape}")
end

def do_logs(distro, pms)
  ok = true
  if need_cmd("logrotate", distro, pms) && File.exist?("/etc/logrotate.conf")
    backup_config_file("/etc/logrotate.conf")
    ok = false unless run_priv_logged("logrotate", "-f", "/etc/logrotate.conf")
  end
  if which("journalctl")
    ok = false unless run_priv_logged("journalctl", "--rotate") && run_priv_logged("journalctl", "--vacuum-size=1M")
  end
  ok
end

def do_drop_caches
  drop_path = "/proc/sys/vm/drop_caches"
  return true unless File.exist?(drop_path)

  run_quiet_logged("sync") && run_priv_logged("sh", "-c", "echo 3 > #{drop_path.shellescape}")
end

# curses menu for selecting steps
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
    width = [max_x - 4, 24].max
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
    win.addstr("System Maintenance Selection (rev #{SCRIPT_REVISION})"[0, width])
    win.attroff(Curses::A_BOLD)

    win.setpos(2, 2)
    win.addstr("j/k: move | Space: toggle | a: all | r: routine default | n: none | Enter: run | q: quit"[0, width])

    visible_slice = rows[scroll_offset, visible_rows] || []
    visible_slice.each_with_index do |r, offset_idx|
      r_idx = scroll_offset + offset_idx
      y = list_start_y + offset_idx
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

    status_y = [list_start_y + visible_slice.length + 1, max_y - 2].min
    win.setpos(status_y, 2)
    win.addstr("Selected: #{selected.count(true)}/#{steps.length}  |  Log dir: #{File.basename(LOGS_DIR)}")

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

def select_steps_fallback(steps)
  unless File.readable?("/dev/tty")
    return steps.each_with_index.filter_map { |st, i| { step: st, index: i } if st[:default_selected] }
  end

  steps.each_with_index { |st, idx| say "  #{idx + 1}. #{st[:title]} (#{st[:category]})" }
  raw = ask_tty("Steps [default/all/1,2,.../q]: ")&.strip&.downcase
  return nil if raw.nil? || %w[q quit c cancel].include?(raw)
  return steps.each_with_index.filter_map { |st, i| { step: st, index: i } if st[:default_selected] } if %w["" d default r routine].include?(raw)
  return steps.each_with_index.map { |st, i| { step: st, index: i } } if %w[a all].include?(raw)

  nums = raw.split(",").map(&:strip).reject(&:empty?)
  return nil if nums.empty? || !nums.all? { |n| n.match?(/\A\d+\z/) && n.to_i.between?(1, steps.length) }

  nums.map { |n| n.to_i - 1 }.uniq.sort.map { |i| { step: steps[i], index: i } }
end

def select_steps(steps, routine_cat)
  if CLI_OPTS[:auto_section_a]
    return steps.each_with_index.filter_map { |st, i| { step: st, index: i } if st[:category] == routine_cat }
  end

  (HAS_CURSES && File.readable?("/dev/tty")) ? select_steps_curses(steps) : select_steps_fallback(steps)
end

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

arch = Etc.uname[:machine] || RbConfig::CONFIG["host_cpu"] || "unknown"
abort "Unsupported arch '#{arch}' (x86_64 only)." unless arch == "x86_64"

os_rel = read_os_release
distro = detect_distro(os_rel)
is_mint = linux_mint?(os_rel)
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

all_steps = [
  { category: cat_a, default_selected: true,  title: "Native package updates", fn: -> { do_pkg_updates(distro, pms, is_mint) } },
  { category: cat_a, default_selected: true,  title: "Package cache cleanup", fn: -> { do_cache_cleanup(distro, pms) } },
  { category: cat_a, default_selected: true,  title: "Filesystem trim", fn: -> { do_filesystem_trim(distro, pms) } },
  { category: cat_a, default_selected: true,  title: "Git repositories in ~/build", fn: -> { do_git_repos_update } },
  { category: cat_a, default_selected: true,  title: "Thumbnail cleanup", fn: -> { do_thumbnail_cleanup } },
  { category: cat_a, default_selected: true,  title: "Bash history sort (curses)", fn: -> { do_bash_history_sort } },

  { category: cat_b, default_selected: false, title: "pip updates (user/system/both)", fn: -> { do_pip_updates(distro, pms) } },

  { category: cat_c, default_selected: false, title: "Drop caches (3)", fn: -> { do_drop_caches } },
  { category: cat_c, default_selected: false, title: "Aggressive log cleanup", fn: -> { do_logs(distro, pms) } },
  { category: cat_c, default_selected: false, title: "BleachBit / CCleaner cleanup (curses)", fn: -> { do_bleachbit_cleanup(distro, pms) } },
  { category: cat_c, default_selected: false, title: "SMART readouts (curses drive picker)", fn: -> { do_smart_readouts(distro, pms) } },
  { category: cat_c, default_selected: false, title: "ext4 defragmentation (mounted ext4, SSD guard)", fn: -> { do_ext4_defrag(distro, pms) } },
  { category: cat_c, default_selected: false, title: "Free space erasure (curses modes + SSD warning)", fn: -> { do_free_space_erasure(distro, pms) } },
  { category: cat_c, default_selected: false, title: "ntfsfix -bd (unmounted NTFS)", fn: -> { do_ntfsfix_unmounted(distro, pms) } },
  { category: cat_c, default_selected: false, title: "Deleted file free-space scan (save/delete/restore)", fn: -> { do_deleted_file_scan(distro, pms) } },
  { category: cat_c, default_selected: false, title: "Winetricks self-update (curses)", fn: -> { do_winetricks_self_update(distro, pms) } },
  { category: cat_c, default_selected: false, title: "Wipe ~/.wine & silently reinstall verbs", fn: -> { do_wine_wipe_and_reinstall_verbs(distro, pms) } },
  { category: cat_c, default_selected: false, title: "Wipe ~/.wine completely (no verb retention)", fn: -> { do_wine_wipe_only } }
]

chosen_entries = select_steps(all_steps, cat_a)
if chosen_entries.nil?
  say "Cancelled before making any changes."
  exit 0
end

results = Array.new(all_steps.length, nil)
chosen_entries.each { |entry| run_single_step(entry, results) }

say "\n================ Summary ================"
all_steps.each_with_index do |st, idx|
  mark = case results[idx]
         when true  then "[✓]"
         when false then "[✗]"
         else            "[ ]"
         end
  say "#{mark} #{st[:title]} (#{st[:category]})"
end
say "========================================="
say "Config backups saved in: #{BACKUP_DIR}"
say "Per-step logs saved in: #{LOGS_DIR}"

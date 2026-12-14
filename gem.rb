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
SCRIPT_REVISION = "2026.12.14.60"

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
STDOUT_MUTEX = Mutex.new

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
@sudo_auth_declined = false
@sudo_keepalive_started = false
@sudo_keepalive_mutex = Mutex.new

# keep sudo timestamp fresh so short sudo timeouts (e.g. Fedora 5m default) do not expire mid-run
def start_sudo_keepalive
  return if Process.euid.zero? || !which("sudo")

  @sudo_keepalive_mutex.synchronize do
    return if @sudo_keepalive_started

    @sudo_keepalive_started = true
    Thread.new do
      loop do
        sleep 60
        break unless system("sudo", "-n", "-v", out: File::NULL, err: File::NULL)
      end
      @sudo_keepalive_mutex.synchronize { @sudo_keepalive_started = false }
    end
  end
end

# ask for sudo password on the terminal when needed
def ensure_sudo_session(force_prompt: false, allow_retry: false)
  return true if Process.euid.zero?
  return false unless which("sudo")

  if system("sudo", "-n", "true", out: File::NULL, err: File::NULL)
    @sudo_auth_declined = false
    start_sudo_keepalive
    return true
  end
  return false if @sudo_auth_declined || (!allow_retry && @sudo_prompt_attempted) || !File.readable?("/dev/tty")

  @sudo_prompt_attempted = true
  say(force_prompt ? "First-run setup requires sudo; authenticating..." : "Sudo session expired or inactive; authenticating...")
  ok = STDOUT_MUTEX.synchronize do
    File.open("/dev/tty", "r+") do |tty|
      system("sudo", "-v", in: tty, out: tty, err: tty)
    end
  end
  if ok && system("sudo", "-n", "true", out: File::NULL, err: File::NULL)
    @sudo_auth_declined = false
    start_sudo_keepalive
    true
  else
    @sudo_auth_declined = true
    false
  end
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

# add sudo -n when needed, re-authenticating if the sudo session expired
def priv_cmd(*args)
  return args if Process.euid.zero?

  if can_run_privileged_cmd? || ensure_sudo_session(allow_retry: true)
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
    owner_name = target_non_root_user || SERVICE_USER
    begin
      pw = Etc.getpwnam(owner_name)
      FileUtils.chown(pw.uid, pw.gid, dir_path)
    rescue ArgumentError
      # user may not exist yet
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

# install curses gem if missing and re-run the script once
def ensure_curses_gem_installed
  return if HAS_CURSES || ENV["GEM_RUBY_CURSES_TRIED"] == "1" || !File.readable?("/dev/tty")

  say "Ruby curses gem not found; attempting to install..."
  gem_cmd = Process.euid.zero? ? ["gem", "install", "curses"] : ["gem", "install", "--user-install", "curses"]
  installed = if which("apt-get")
                system(*priv_cmd("apt-get", "update"), out: File::NULL, err: File::NULL) &&
                  system(*priv_cmd("apt-get", "install", "-y", "ruby-curses"), out: File::NULL, err: File::NULL)
              elsif which("pacman")
                system(*priv_cmd("pacman", "-S", "--noconfirm", "--needed", "ncurses", "base-devel"), out: File::NULL, err: File::NULL) &&
                  which("gem") && system(*gem_cmd, out: File::NULL, err: File::NULL)
              elsif which("dnf")
                system(*priv_cmd("dnf", "install", "-y", "ruby-devel", "ncurses-devel", "gcc", "make", "redhat-rpm-config"), out: File::NULL, err: File::NULL) &&
                  which("gem") && system(*gem_cmd, out: File::NULL, err: File::NULL)
              else
                which("gem") && system(*gem_cmd, out: File::NULL, err: File::NULL)
              end

  if installed && system("ruby", "-rcurses", "-e", "", out: File::NULL, err: File::NULL)
    say "Installed curses; restarting script..."
    exec({ "GEM_RUBY_CURSES_TRIED" => "1" }, "ruby", current_script_path || __FILE__, *ARGV)
  else
    warn_say "Could not auto-install curses; continuing with plain text menu."
  end
rescue StandardError => e
  warn_say "Curses auto-install skipped/failed: #{e.message}"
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

  ruby_cmp_script = <<~'RB'.tr("\n", " ")
    rem = File.read(ARGV[0])[/^\s*SCRIPT_REVISION\s*=\s*["']([^"']+)["']/, 1].to_s.strip;
    loc = File.exist?(ARGV[1]) ? File.read(ARGV[1])[/^\s*SCRIPT_REVISION\s*=\s*["']([^"']+)["']/, 1].to_s.strip : "";
    exit(!rem.empty? && rem != loc && Gem::Version.new(rem) > Gem::Version.new(loc) ? 0 : 1)
  RB

  version_cmp_ruby = "ruby -e #{ruby_cmp_script.strip.shellescape} \"$dl\" #{escaped_bin} 2>/dev/null"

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

# install cron/cronie if missing and enable its service
def ensure_cron_installed
  return true if cron_available?

  say "No cron daemon detected; installing cron..."
  installed = if which("apt-get")
                system(*priv_cmd("apt-get", "update"), out: File::NULL, err: File::NULL) &&
                  system(*priv_cmd("apt-get", "install", "-y", "cron"), out: File::NULL, err: File::NULL)
              elsif which("pacman")
                system(*priv_cmd("pacman", "-S", "--noconfirm", "--needed", "cronie"), out: File::NULL, err: File::NULL)
              elsif which("dnf")
                system(*priv_cmd("dnf", "install", "-y", "cronie"), out: File::NULL, err: File::NULL)
              else
                false
              end

  if installed && systemd_available?
    %w[cron cronie crond].each do |svc|
      break if system(*priv_cmd("systemctl", "enable", "--now", svc), out: File::NULL, err: File::NULL)
    end
  end

  cron_available?
end

# install or update the cron job for boot repair and hourly updates
def ensure_sudoers_cron_job
  unless ensure_cron_installed
    warn_say "Failed to install cron; skipping cron job setup."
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

# run startup setup in order: sudo, curses, user first, then home folder, updates, sync, sudoers, and watchdog
ensure_sudo_session unless Process.euid.zero?
ensure_curses_gem_installed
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

  copied = false
  if File.readable?(path)
    begin
      FileUtils.cp(path, dest, preserve: true)
      copied = File.exist?(dest)
    rescue StandardError
      copied = false
    end
  end

  if !copied && can_run_privileged_cmd?
    copied = system("sudo", "-n", "cp", "-a", path, dest, out: File::NULL, err: File::NULL)
  end

  if copied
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
  when "pacman"
    args.include?("--verbose") ? args : args + ["--verbose"]
  when "yay", "paru"
    args.include?("--verbose") ? args : args + ["--verbose"]
  when "brew"
    args.include?("--verbose") || args.include?("-v") ? args : args + ["--verbose"]
  when "flatpak"
    args.include?("-v") || args.include?("--verbose") ? args : args + ["-v"]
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

  code = $?&.exitstatus || (ok ? 0 : 1)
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
  Curses.stdscr.keypad(true)
  Curses.refresh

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

# single-choice selector with plain TTY fallback when curses is unavailable
def select_one_option(options, title:, hint: "j/k or Up/Down: move | Enter: select | q: cancel")
  return nil if options.nil? || options.empty?

  if HAS_CURSES && File.readable?("/dev/tty")
    return select_one_curses(options, title: title, hint: hint)
  end

  return nil unless File.readable?("/dev/tty")

  say "  #{title}:"
  options.each_with_index do |opt, idx|
    label_txt = opt.is_a?(Hash) ? opt[:label].to_s : opt.to_s
    say "    #{idx + 1}. #{label_txt}"
  end
  raw = ask_tty("Choice [1-#{options.length}/q]: ")&.strip&.downcase
  return nil if raw.nil? || %w[q quit c cancel].include?(raw)
  return options[raw.to_i - 1] if raw.match?(/\A\d+\z/) && raw.to_i.between?(1, options.length)

  nil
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
  ["debian", "nvme"] => "nvme-cli",
  ["debian", "e4defrag"] => "e2fsprogs",
  ["debian", "debugfs"] => "e2fsprogs",
  ["debian", "btrfs"] => "btrfs-progs",
  ["debian", "xfs_fsr"] => "xfsprogs",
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
  ["arch", "nvme"] => "nvme-cli",
  ["arch", "e4defrag"] => "e2fsprogs",
  ["arch", "debugfs"] => "e2fsprogs",
  ["arch", "btrfs"] => "btrfs-progs",
  ["arch", "xfs_fsr"] => "xfsprogs",
  ["arch", "ntfsfix"] => "ntfsprogs",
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
  ["fedora", "nvme"] => "nvme-cli",
  ["fedora", "e4defrag"] => "e2fsprogs",
  ["fedora", "debugfs"] => "e2fsprogs",
  ["fedora", "btrfs"] => "btrfs-progs",
  ["fedora", "xfs_fsr"] => "xfsprogs",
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

FLATPAK_PKGS = {
  "debian" => ["flatpak"],
  "arch" => ["flatpak"],
  "fedora" => ["flatpak"]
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
    "ntfs" => %w[ntfs-3g ntfsprogs],
    "ntfs3" => %w[ntfs-3g ntfsprogs],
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

# check whether a distro package is already installed
def pkg_installed_for_distro?(pkg, distro, pms)
  return false if pkg.to_s.strip.empty?

  case distro
  when "debian"
    return false unless pms[:dpkg]

    system("dpkg", "-s", pkg, out: File::NULL, err: File::NULL)
  when "arch"
    return false unless pms[:pacman]

    system("pacman", "-Qq", pkg, out: File::NULL, err: File::NULL)
  when "fedora"
    return false unless which("rpm")

    system("rpm", "-q", pkg, out: File::NULL, err: File::NULL)
  else
    false
  end
rescue StandardError
  false
end

# install a small helper tool if it is missing
def need_cmd(cmd, distro, pms)
  return true if which(cmd)
  return false if INSTALLED_CMDS[[distro, cmd]]

  pkg = PKG_MAP[[distro, cmd]]
  unless pkg
    warn_say "  No package mapping for '#{cmd}' on distro '#{distro}'."
    return false
  end

  INSTALLED_CMDS[[distro, cmd]] = true
  if pkg_installed_for_distro?(pkg, distro, pms)
    return which(cmd)
  end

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

  missing_pkgs = pkgs.reject { |pkg| pkg_installed_for_distro?(pkg, distro, pms) }
  return [py_cmd, pip_cmd] if missing_pkgs.empty?

  say "  Installing Python/pip dependencies (#{missing_pkgs.join(', ')}) for '#{distro}'..."
  install_distro_packages(missing_pkgs, distro, pms)
  [%w[python3 python].find { |c| which(c) }, %w[pip3 pip].find { |c| which(c) }]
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

# block device discovery, accurate lsblk parsing, and SSD check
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

      real_dev = File.realpath(dev) rescue dev
      [dev, real_dev].uniq.each do |d_key|
        mounts_by_dev[d_key] ||= []
        mounts_by_dev[d_key] << { mountpoint: mp, fstype: fstype }
      end
    end
  end

  entries = []
  col_variants = [
    "NAME,TYPE,FSTYPE,MOUNTPOINTS,SIZE,RM",
    "NAME,TYPE,FSTYPE,MOUNTPOINT,SIZE,RM"
  ]

  if which("lsblk")
    col_variants.each do |cols|
      json_out, json_st = Open3.capture2("lsblk", "-pJ", "-o", cols, err: File::NULL)
      next unless json_st.success? && !json_out.to_s.strip.empty?

      flatten_lsblk_json = lambda do |node|
        return unless node.is_a?(Hash)

        dev = node["name"].to_s
        dev_type = node["type"].to_s
        fstype = node["fstype"].to_s
        mps = Array(node["mountpoints"]).compact.map(&:to_s).reject(&:empty?)
        mp = mps.first.to_s
        if mp.empty? && node["mountpoint"]
          mp = node["mountpoint"].to_s
        end
        size = node["size"].to_s
        rm = node["rm"].to_s

        real_dev = File.realpath(dev) rescue dev
        m_list = mounts_by_dev[dev] || mounts_by_dev[real_dev] || []
        if fstype.empty? && !m_list.empty?
          fstype = m_list.first[:fstype].to_s
        end
        if mp.empty? && !m_list.empty?
          mp = m_list.first[:mountpoint].to_s
        end

        unless dev.empty?
          entries << {
            device: dev,
            type: dev_type,
            fstype: fstype,
            mountpoint: mp,
            mounted: !mp.empty?,
            size: size,
            removable: rm == "true" || rm == "1"
          }
        end

        Array(node["children"]).each { |ch| flatten_lsblk_json.call(ch) }
      end

      begin
        parsed = JSON.parse(json_out)
        Array(parsed["blockdevices"]).each { |bd| flatten_lsblk_json.call(bd) }
        return entries unless entries.empty?
      rescue JSON::ParserError
        # try next column variant or pair output below
      end
    end

    col_variants.each do |cols|
      out, st = Open3.capture2("lsblk", "-pP", "-o", cols, err: File::NULL)
      next unless st.success? && !out.to_s.strip.empty?

      out.lines.each do |line|
        m = line.match(/\ANAME="([^"]*)".*?\bTYPE="([^"]*)".*?(?:\bFSTYPE="([^"]*)")?.*?(?:\bMOUNTPOINTS?="([^"]*)")?.*?(?:\bSIZE="([^"]*)")?.*?(?:\bRM="([^"]*)")?/)
        next unless m

        dev = m[1].to_s
        next if dev.empty?

        dev_type = m[2].to_s
        fstype = m[3].to_s
        mp = m[4].to_s.split.first.to_s
        size = m[5].to_s
        rm = m[6].to_s

        real_dev = File.realpath(dev) rescue dev
        m_list = mounts_by_dev[dev] || mounts_by_dev[real_dev] || []
        if fstype.empty? && !m_list.empty?
          fstype = m_list.first[:fstype].to_s
        end
        if mp.empty? && !m_list.empty?
          mp = m_list.first[:mountpoint].to_s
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
      return entries unless entries.empty?
    end
  end

  # fallback from /sys/block and /proc/mounts if lsblk produced nothing
  seen_devs = {}
  if Dir.exist?("/sys/block")
    Dir.children("/sys/block").sort.each do |base|
      next if base.start_with?("loop", "ram", "zram", "dm-")

      dev = "/dev/#{base}"
      next unless File.exist?(dev)
      next if seen_devs[dev]

      seen_devs[dev] = true
      sectors = File.read("/sys/block/#{base}/size").strip.to_i rescue 0
      bytes = sectors * 512
      size_str = if bytes >= (1024**4)
                   format("%.1fT", bytes.to_f / (1024**4))
                 elsif bytes >= (1024**3)
                   format("%.1fG", bytes.to_f / (1024**3))
                 elsif bytes >= (1024**2)
                   format("%.1fM", bytes.to_f / (1024**2))
                 else
                   ""
                 end
      rm_val = File.read("/sys/block/#{base}/removable").strip rescue "0"
      m_list = mounts_by_dev[dev] || []
      entries << {
        device: dev,
        type: "disk",
        fstype: m_list.first ? m_list.first[:fstype].to_s : "",
        mountpoint: m_list.first ? m_list.first[:mountpoint].to_s : "",
        mounted: !m_list.empty?,
        size: size_str,
        removable: rm_val == "1"
      }
    end
  end

  mounts_by_dev.each do |dev, m_list|
    next if seen_devs[dev]

    seen_devs[dev] = true
    entries << {
      device: dev,
      type: dev.start_with?("/dev/mapper/") ? "lvm" : "part",
      fstype: m_list.first[:fstype].to_s,
      mountpoint: m_list.first[:mountpoint].to_s,
      mounted: true,
      size: "",
      removable: false
    }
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

NON_FS_TOKENS = %w[
  swap squashfs tmpfs devtmpfs proc sysfs cgroup2 overlay
  crypto_luks lvm2_member iso9660 udf
].freeze

EXCLUDED_WIPE_MOUNTPOINTS = %w[/boot /boot/efi /efi].freeze

def safe_user_data_mountpoint?(mp)
  s = mp.to_s.strip
  return false if s.empty?
  return false if EXCLUDED_WIPE_MOUNTPOINTS.include?(s)
  return false if s.start_with?("/snap/", "/run/", "/sys/", "/proc/", "/dev/")

  true
end

def detected_filesystem_types(devices = discover_block_devices)
  devices.filter_map do |d|
    ft = d[:fstype].to_s.strip.downcase
    next if ft.empty?
    next if ft.match?(/\A\d+(?:\.\d+)?[kmgtpe]i?b?\z/i)
    next if NON_FS_TOKENS.include?(ft)

    ft
  end.uniq.sort
end

def maybe_install_detected_fs_packages(distro, pms)
  devices = discover_block_devices
  fs_types = detected_filesystem_types(devices)
  say "  Autodetected filesystem types: #{fs_types.empty? ? 'none' : fs_types.join(', ')}"
  return true if fs_types.empty?

  per_distro_map = FS_PKG_MAP[distro] || {}
  candidate_pkgs = fs_types.flat_map { |ft| per_distro_map[ft] || [] }
  candidate_pkgs << "smartmontools" unless which("smartctl")
  missing_pkgs = candidate_pkgs.map(&:to_s).map(&:strip).reject(&:empty?).uniq.reject do |pkg|
    pkg_installed_for_distro?(pkg, distro, pms)
  end

  if missing_pkgs.empty?
    say "  All relevant filesystem/disk packages are already installed."
    return true
  end

  ans = ask_tty("Install missing filesystem/disk packages (#{missing_pkgs.join(', ')})? [y/N]: ")&.strip&.downcase
  return true unless %w[y yes].include?(ans)

  install_distro_packages(missing_pkgs, distro, pms)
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
  Curses.stdscr.keypad(true)
  Curses.refresh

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
    win.addstr("Selected: #{selected.count(true)}/#{candidates.length}"[0, width])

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

def run_smart_logged(*cmd, log_path: current_log_file)
  actual = running_as_service_user? ? cmd.map(&:to_s) : priv_cmd(*cmd).map(&:to_s)
  log_line("CMD (chdir=#{Dir.pwd}): #{actual.join(' ')}", log_path)
  out, status = Open3.capture2e(*actual)
  append_log_raw(out, log_path)
  log_line("[exit=#{status.exitstatus}]", log_path)

  # smartctl returns bitmask exit codes; bits 0-1 (value 1 or 2) indicate CLI/open failure
  is_smartctl = File.basename(cmd[0].to_s) == "smartctl"
  ok = status.success? || (is_smartctl && (status.exitstatus & 0x03).zero?)

  if ok && !out.to_s.empty?
    STDOUT_MUTEX.synchronize { puts(out) }
  end
  ok
rescue StandardError => e
  log_line("CMD ERROR: #{e.message}", log_path)
  false
end

# disk actions
def do_smart_readouts(distro, pms)
  maybe_install_detected_fs_packages(distro, pms)
  has_smartctl = need_cmd("smartctl", distro, pms)

  drives = discover_block_devices.select { |d| d[:type] == "disk" && !d[:device].start_with?("/dev/loop", "/dev/zram", "/dev/ram") }
  chosen = select_disk_targets(drives, title: "SMART Readouts - Select Drives", hint: "Physical disks")
  return true if chosen.empty?

  has_nvme_selected = chosen.any? { |drv| base_block_device_name(drv[:device]).to_s.start_with?("nvme") }
  if has_nvme_selected && !which("nvme")
    need_cmd("nvme", distro, pms)
  end

  all_ok = true
  chosen.each do |drv|
    dev = drv[:device]
    say "  === SMART readout for #{dev} ==="
    is_nvme = base_block_device_name(dev).to_s.start_with?("nvme")

    ok = if has_smartctl
           if is_nvme
             run_smart_logged("smartctl", "-d", "nvme", "-H", "-A", dev) ||
               run_smart_logged("smartctl", "-d", "nvme", "-a", dev) ||
               run_smart_logged("smartctl", "-H", "-A", dev) ||
               run_smart_logged("smartctl", "-a", dev)
           else
             run_smart_logged("smartctl", "-H", "-A", dev) ||
               run_smart_logged("smartctl", "-a", dev)
           end
         else
           false
         end

    if !ok && is_nvme && which("nvme")
      ok = run_smart_logged("nvme", "smart-log", dev)
    end

    unless ok
      warn_say "  SMART/NVMe readout failed or unavailable for #{dev}."
      all_ok = false
    end
  end
  all_ok
end

def do_fs_defrag(distro, pms)
  maybe_install_detected_fs_packages(distro, pms)

  supported_fs = %w[ext4 btrfs xfs]
  targets = discover_block_devices.select do |d|
    d[:mounted] && supported_fs.include?(d[:fstype].to_s.downcase) && safe_user_data_mountpoint?(d[:mountpoint])
  end
  chosen = select_disk_targets(targets, title: "Filesystem Defragmentation - Mounted ext4/btrfs/xfs Only", hint: "Mounted ext4/btrfs/xfs")
  return true if chosen.empty?

  all_ok = true
  chosen.each do |vol|
    fs = vol[:fstype].to_s.downcase
    if ssd_or_non_rotational?(vol[:device])
      warn_say "  SSD / non-rotational drive detected for #{vol[:device]} (#{vol[:mountpoint]}); defragmenting SSDs adds write wear."
      override = ask_tty("Type DEFRAG SSD to override protection on #{vol[:mountpoint]}: ")&.strip
      unless override == "DEFRAG SSD"
        say "  Skipped SSD volume #{vol[:mountpoint]}."
        next
      end
    end

    say "  Defragmenting mounted #{fs} #{vol[:device]} (#{vol[:mountpoint]})..."
    ok = case fs
         when "ext4"
           need_cmd("e4defrag", distro, pms) && run_priv_logged("e4defrag", vol[:mountpoint])
         when "btrfs"
           need_cmd("btrfs", distro, pms) && run_priv_logged("btrfs", "filesystem", "defragment", "-r", vol[:mountpoint])
         when "xfs"
           need_cmd("xfs_fsr", distro, pms) && run_priv_logged("xfs_fsr", "-v", vol[:mountpoint])
         else
           false
         end
    all_ok = false unless ok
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
  Curses.stdscr.keypad(true)
  Curses.refresh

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

ERASURE_BLOCKSIZES = [
  { key: "512K", label: "512K (slower, low RAM overhead)" },
  { key: "1M",   label: "1M (conservative)" },
  { key: "4M",   label: "4M (balanced default)" },
  { key: "8M",   label: "8M (fast)" },
  { key: "16M",  label: "16M (faster for NVMe/SSD)" },
  { key: "64M",  label: "64M (max throughput, higher RAM)" }
].freeze

# dd intentionally stops with ENOSPC ("No space left on device", exit 1) once free space is full
def write_pass_to_file(pass_type, target_file, blocksize: "4M")
  bs = blocksize.to_s.strip
  bs = "4M" if bs.empty?

  case pass_type
  when :zero
    run_priv_logged("dd", "if=/dev/zero", "of=#{target_file}", "bs=#{bs}", "status=none")
  when :random
    run_priv_logged("dd", "if=/dev/urandom", "of=#{target_file}", "bs=#{bs}", "status=none")
  when :ones
    cmd = "tr '\\000' '\\377' < /dev/zero | dd of=#{target_file.shellescape} bs=#{bs.shellescape} status=none"
    run_priv_logged("/bin/sh", "-c", cmd)
  else
    return false
  end

  File.exist?(target_file) && (File.size(target_file) > 0 || run_priv_logged("test", "-s", target_file))
rescue StandardError
  false
end

def do_free_space_erasure(_distro = "other", _pms = {})
  targets = discover_block_devices.select do |d|
    d[:mounted] && safe_user_data_mountpoint?(d[:mountpoint]) && !NON_FS_TOKENS.include?(d[:fstype].to_s.downcase)
  end
  chosen_vols = select_disk_targets(targets, title: "Free Space Erasure - Mounted Volumes Only", hint: "Mounted volumes")
  return true if chosen_vols.empty?

  has_ssd = chosen_vols.any? { |vol| ssd_or_non_rotational?(vol[:device]) }
  mode = if HAS_CURSES && File.readable?("/dev/tty")
           select_erasure_method_curses(ERASURE_MODES, ssd_warning: has_ssd)
         else
           warn_say "  WARNING: Non-rotational/SSD volume selected - overwriting free space adds SSD write wear." if has_ssd
           select_one_option(ERASURE_MODES, title: "Select Free Space Erasure Method")
         end
  if mode.nil?
    say "  Cancelled free space erasure."
    return true
  end

  bs_choice = select_one_option(ERASURE_BLOCKSIZES, title: "Select dd Block Size")
  if bs_choice.nil?
    say "  Cancelled free space erasure."
    return true
  end
  blocksize = bs_choice[:key]

  confirm = ask_tty("Erase free space on #{chosen_vols.map { |c| c[:mountpoint] }.join(', ')} using '#{mode[:label]}' (bs=#{blocksize})? [y/N]: ")&.strip&.downcase
  unless %w[y yes].include?(confirm)
    say "  Cancelled free space erasure."
    return true
  end

  all_ok = true
  chosen_vols.each do |vol|
    mp = vol[:mountpoint]
    work_file = File.join(mp, ".gem_ruby_erasure_#{Process.pid}.bin")
    say "  Erasing free space on #{vol[:device]} (#{mp}) via #{mode[:label]} (bs=#{blocksize})..."

    pass_ok = true
    begin
      mode[:passes].each_with_index do |ptype, pass_idx|
        say "    Pass #{pass_idx + 1}/#{mode[:passes].length} (#{ptype}, bs=#{blocksize})..."
        pass_ok = false unless write_pass_to_file(ptype, work_file, blocksize: blocksize)
        run_quiet_logged("sync")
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

  candidates = discover_block_devices.select do |d|
    ft = d[:fstype].to_s.strip.downcase
    next false if d[:device].to_s.empty?
    next false if d[:device].start_with?("/dev/loop", "/dev/zram", "/dev/ram")
    next false if NON_FS_TOKENS.include?(ft)
    next false if d[:type] == "disk" && ft.empty?

    true
  end
  chosen = select_disk_targets(candidates, title: "Deleted File Free-Space Scan", hint: "Select filesystem volumes")
  return true if chosen.empty?

  action_choice = select_one_option(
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

  restore_base = File.join(caller_home_dir, "restore")
  ensure_dir_for_service_user(LOGS_DIR)
  ensure_dir_for_service_user(restore_base)
  list_file = File.join(LOGS_DIR, "deleted_files_#{RUN_STAMP}.txt")
  restore_root = File.join(restore_base, "recovered_files_#{RUN_STAMP}")

  all_ok = true
  chosen.each do |tgt|
    dev = tgt[:device]
    say "  Scanning #{dev} for deleted files..."
    findings = []

    if which("fls")
      cmd = priv_cmd("fls", "-r", "-d", "-p", dev)
      log_line("CMD: #{cmd.join(' ')}")
      out, err, st = Open3.capture3(*cmd)
      log_line("[exit=#{st.exitstatus}] stderr=#{err.strip}") unless err.to_s.strip.empty?
      if st.success?
        out.force_encoding("UTF-8").scrub("?").lines.each do |line|
          stripped = line.strip
          next if stripped.empty?

          inode = stripped[/\*\s*([0-9]+)/, 1]
          findings << { target: dev, raw: stripped, inode: inode }
        end
      else
        warn_say "  fls failed on #{dev}: #{err.strip}" unless err.to_s.strip.empty?
      end
    elsif which("debugfs") && tgt[:fstype].to_s.downcase == "ext4"
      cmd = priv_cmd("debugfs", "-R", "lsdel", dev)
      log_line("CMD: #{cmd.join(' ')}")
      out, err, st = Open3.capture3(*cmd)
      log_line("[exit=#{st.exitstatus}] stderr=#{err.strip}") unless err.to_s.strip.empty?
      if st.success?
        out.force_encoding("UTF-8").scrub("?").lines.drop(1).each do |line|
          stripped = line.strip
          next if stripped.empty?

          cols = stripped.split(/\s+/)
          inode = cols.first if cols.first&.match?(/\A\d+\z/)
          findings << { target: dev, raw: stripped, inode: inode }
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
    log_line("Scan #{dev}: #{findings.length} deleted entry/entries saved to #{list_file}")

    case action_choice[:key]
    when :restore
      recoverable = findings.reject { |item| item[:inode].to_s.empty? }
      if which("icat") && !recoverable.empty?
        target_rec_dir = File.join(restore_root, File.basename(dev))
        ensure_dir_for_service_user(target_rec_dir)
        restored_count = 0
        recoverable.each_with_index do |item, i|
          out_path = File.join(target_rec_dir, "inode_#{item[:inode]}_#{i}.bin")
          cmd = "#{priv_cmd('icat', dev, item[:inode]).map(&:shellescape).join(' ')} > #{out_path.shellescape} 2>/dev/null"
          if run_priv_logged("/bin/sh", "-c", cmd) && File.exist?(out_path) && File.size(out_path).positive?
            restored_count += 1
          else
            run_priv_logged("rm", "-f", out_path)
          end
        end
        owner_user = target_non_root_user
        if owner_user && !owner_user.empty?
          run_priv_logged("chown", "-R", owner_user, target_rec_dir)
        end
        say "  Restored #{restored_count}/#{recoverable.length} non-empty file(s) to #{target_rec_dir}."
      else
        say "  No recoverable inodes or icat unavailable; list saved at #{list_file}."
      end
    when :delete
      if confirm_curses(
        title: "Delete/wipe found deleted-file entries/free space on #{dev}?",
        yes_label: "Confirm delete/wipe",
        no_label: "Skip"
      )
        if safe_user_data_mountpoint?(tgt[:mountpoint]) && !NON_FS_TOKENS.include?(tgt[:fstype].to_s.downcase)
          zero_tmp = File.join(tgt[:mountpoint], ".gem_ruby_del_wipe_#{Process.pid}.bin")
          begin
            write_pass_to_file(:zero, zero_tmp)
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
  choice = select_one_option(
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
  args = [pip_cmd, "list", "--outdated", "-v", "--format=json"]
  args << "--user" if scope == :user

  out, st = if scope == :user
              Open3.capture2(*args, err: File::NULL)
            else
              Open3.capture2(*priv_cmd(*args), err: File::NULL)
            end
  return [] unless st.success? && !out.to_s.strip.empty?

  JSON.parse(out).filter_map do |row|
    name = row["name"].to_s.strip
    next if name.empty?

    if scope == :system
      installer = row["installer"].to_s.strip.downcase
      location = row["location"].to_s.strip
      next unless installer == "pip"
      next if location.start_with?("/usr/lib/python3/dist-packages")
    end

    name
  end.uniq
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
    run_retry(2, 5, pip_cmd, "install", "--user", "--break-system-packages", "-U", *pkgs, mode: :human) ||
      run_retry(2, 5, pip_cmd, "install", "--user", "-U", *pkgs, mode: :human)
  else
    run_retry(2, 5, pip_cmd, "install", "--break-system-packages", "-U", *pkgs, mode: :priv) ||
      run_retry(2, 5, pip_cmd, "install", "-U", *pkgs, mode: :priv)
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

# browser profile discovery & curses picker (firefox native/snap/flatpak, chrome, chromium, brave, edge)
BROWSER_SPECS = [
  { name: "Firefox", cache_root: ->(h) { File.join(h, ".cache", "mozilla", "firefox") }, profile_root: ->(h) { File.join(h, ".mozilla", "firefox") } },
  { name: "Firefox (Snap)", cache_root: ->(h) { File.join(h, "snap", "firefox", "common", ".cache", "mozilla", "firefox") }, profile_root: ->(h) { File.join(h, "snap", "firefox", "common", ".mozilla", "firefox") } },
  { name: "Firefox (Flatpak)", cache_root: ->(h) { File.join(h, ".var", "app", "org.mozilla.firefox", "cache", "mozilla", "firefox") }, profile_root: ->(h) { File.join(h, ".var", "app", "org.mozilla.firefox", ".mozilla", "firefox") } },
  { name: "Google Chrome", cache_root: ->(h) { File.join(h, ".cache", "google-chrome") }, profile_root: ->(h) { File.join(h, ".config", "google-chrome") } },
  { name: "Chromium", cache_root: ->(h) { File.join(h, ".cache", "chromium") }, profile_root: ->(h) { File.join(h, ".config", "chromium") } },
  { name: "Brave", cache_root: ->(h) { File.join(h, ".cache", "BraveSoftware", "Brave-Browser") }, profile_root: ->(h) { File.join(h, ".config", "BraveSoftware", "Brave-Browser") } },
  { name: "Microsoft Edge", cache_root: ->(h) { File.join(h, ".cache", "microsoft-edge") }, profile_root: ->(h) { File.join(h, ".config", "microsoft-edge") } }
].freeze

EXCLUDED_BROWSER_DIRS = [
  "Crash Reports",
  "Pending Pings",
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

    is_firefox = spec[:name].start_with?("Firefox")
    candidates = Dir.children(p_root)
                    .map { |entry| [entry, File.join(p_root, entry)] }
                    .select do |entry, full_path|
                      next false unless File.directory?(full_path)
                      next false if EXCLUDED_BROWSER_DIRS.include?(entry) || entry.start_with?("MEI_")

                      if is_firefox
                        File.exist?(File.join(full_path, "places.sqlite")) ||
                          File.exist?(File.join(full_path, "prefs.js")) ||
                          File.exist?(File.join(full_path, "times.json"))
                      else
                        entry == "Default" || entry.start_with?("Profile ") || File.exist?(File.join(full_path, "History")) || File.exist?(File.join(full_path, "Preferences"))
                      end
                    end

    candidates.sort_by { |entry, _| entry }.each do |entry, full_path|
      per_profile_cache = File.join(c_root, entry)
      cache_dir = Dir.exist?(per_profile_cache) ? per_profile_cache : nil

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
  Curses.stdscr.keypad(true)
  Curses.refresh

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
    win.addstr("Selected profiles: #{selected.count(true)}/#{profiles.length}"[0, width])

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

def select_browser_profiles(profiles)
  return [] if profiles.empty?
  return select_browser_profiles_curses(profiles) if HAS_CURSES && File.readable?("/dev/tty")
  return [] unless File.readable?("/dev/tty")

  say "  Select Browser Profiles (Close browsers first):"
  profiles.each_with_index { |p, i| say "    #{i + 1}. [#{p[:browser]}] #{p[:profile_name]}" }
  raw = ask_tty("Profile numbers (e.g. 1,2), 'all', or 'q' to cancel: ")&.strip&.downcase
  return nil if raw.nil? || %w[q quit c cancel].include?(raw)
  return profiles if %w[a all].include?(raw)

  nums = raw.split(",").map(&:strip).reject(&:empty?)
  return [] if nums.empty? || !nums.all? { |n| n.match?(/\A\d+\z/) && n.to_i.between?(1, profiles.length) }

  nums.map { |n| profiles[n.to_i - 1] }.uniq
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
  Curses.stdscr.keypad(true)
  Curses.refresh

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
    win.addstr("Marked to disable: #{selected.count(true)}/#{entries.length}"[0, width])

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

def select_startup_to_disable(entries)
  return [] if entries.empty?
  return select_startup_to_disable_curses(entries) if HAS_CURSES && File.readable?("/dev/tty")
  return [] unless File.readable?("/dev/tty")

  say "  Startup Audit - Select items to DISABLE:"
  entries.each_with_index do |e, i|
    st_tag = e[:currently_hidden] ? "(already disabled)" : "(#{e[:scope]})"
    say "    #{i + 1}. #{e[:name]} #{st_tag} - #{e[:exec]}"
  end
  raw = ask_tty("Item numbers to disable (e.g. 1,3), or 'q' to cancel: ")&.strip&.downcase
  return nil if raw.nil? || %w[q quit c cancel].include?(raw)

  nums = raw.split(",").map(&:strip).reject(&:empty?)
  return [] if nums.empty? || !nums.all? { |n| n.match?(/\A\d+\z/) && n.to_i.between?(1, entries.length) }

  nums.map { |n| entries[n.to_i - 1] }.uniq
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
    cleared = run_human_logged("/bin/sh", "-c", "wl-copy --clear >/dev/null 2>&1")
  end
  unless cleared
    if need_cmd("xclip", distro, pms)
      cleared = run_human_logged("/bin/sh", "-c", "printf '' | xclip -selection clipboard >/dev/null 2>&1")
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
  Curses.stdscr.keypad(true)
  Curses.refresh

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
    win.addstr("Selected: #{selected.count(true)}/#{items.length}"[0, width])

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

def select_bleachbit_items(items = BLEACHBIT_ITEMS)
  return select_bleachbit_curses(items) if HAS_CURSES && File.readable?("/dev/tty")
  return nil unless File.readable?("/dev/tty")

  say "  BleachBit / CCleaner-Style Cleanup:"
  items.each_with_index do |it, i|
    tag = it[:default_selected] ? " [default]" : ""
    say "    #{i + 1}. #{it[:label]}#{tag}"
  end
  raw = ask_tty("Items [default/all/1,2,.../q]: ")&.strip&.downcase
  return nil if raw.nil? || %w[q quit c cancel].include?(raw)
  return items.select { |it| it[:default_selected] }.map { |it| it[:id] } if %w[d default r routine].include?(raw) || raw.empty?
  return items.map { |it| it[:id] } if %w[a all].include?(raw)

  nums = raw.split(",").map(&:strip).reject(&:empty?)
  return [] if nums.empty? || !nums.all? { |n| n.match?(/\A\d+\z/) && n.to_i.between?(1, items.length) }

  nums.map { |n| items[n.to_i - 1][:id] }.uniq
end

def do_bleachbit_cleanup(distro = "other", pms = {})
  home = caller_home_dir.to_s
  return false if home.empty? || !Dir.exist?(home)

  chosen_ids = select_bleachbit_items(BLEACHBIT_ITEMS)
  return true if chosen_ids.nil? || chosen_ids.empty?

  chosen_profiles = nil
  if chosen_ids.include?(:browser_cache) || chosen_ids.include?(:browser_sqlite_vacuum)
    all_profs = discover_browser_profiles(home)
    chosen_profiles = all_profs.empty? ? [] : (select_browser_profiles(all_profs) || [])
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
      to_disable = select_startup_to_disable(entries)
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
          Dir.glob("/tmp/*", File::FNM_DOTMATCH).each do |p|
            bn = File.basename(p)
            next if bn == "." || bn == ".." || bn.start_with?("gem_ruby")

            st = File.lstat(p) rescue nil
            targets << p if st && st.uid == pw.uid
          end
        end
      end
      targets.select { |p| File.lstat(p) rescue false }.uniq.each { |t| all_ok = false unless run_human_logged("rm", "-rf", t) }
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
  if File.readable?(log_file)
    File.readlines(log_file, chomp: true).each do |line|
      tok = line.strip
      verbs << tok if tok.match?(/\A[a-z0-9_+-]+\z/)
    end
  end
  if which("winetricks") && Dir.exist?(wineprefix)
    out, st = Open3.capture2({ "WINEPREFIX" => wineprefix }, "winetricks", "list-installed", err: File::NULL)
    if st.success?
      out.lines.each do |line|
        tok = line.strip
        verbs << tok if tok.match?(/\A[a-z0-9_+-]+\z/)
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

  run_human_logged("WINEPREFIX=#{wineprefix.shellescape} WINEDEBUG=-all winetricks -q #{verbs.map(&:shellescape).join(' ')}")
end

def do_wine_wipe_only
  home = caller_home_dir.to_s
  wineprefix = File.join(home, ".wine")
  return true unless Dir.exist?(wineprefix)
  return true unless confirm_curses(title: "PERMANENTLY WIPE #{wineprefix} (no verb retention)?", yes_label: "Yes, wipe completely", no_label: "Cancel")

  run_human_logged("rm", "-rf", wineprefix)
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

  %w[/usr/bin/snap /bin/snap /snap/bin/snap /var/lib/snapd/snap/bin/snap].any? do |p|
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

# install and enable snapd on fedora with classic snap support
def install_fedora_snapd(pms)
  return false unless pms[:dnf]

  say "  Snap not installed; installing 'snapd' on Fedora via dnf..."
  return false unless run_retry(2, 5, "dnf", "install", "-y", "snapd")

  if systemd_available?
    run_priv_logged("systemctl", "enable", "--now", "snapd.socket")
  end

  if !File.exist?("/snap") && !File.symlink?("/snap") && Dir.exist?("/var/lib/snapd/snap")
    run_priv_logged("ln", "-s", "/var/lib/snapd/snap", "/snap")
  end

  %w[/var/lib/snapd/snap/bin /snap/bin].each do |snap_bin_dir|
    if File.directory?(snap_bin_dir) && !ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).include?(snap_bin_dir)
      ENV["PATH"] = "#{ENV.fetch('PATH', '')}#{File::PATH_SEPARATOR}#{snap_bin_dir}"
    end
  end

  run_priv_logged("snap", "wait", "system", "seed.loaded") if which("snap")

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
  when "fedora"
    return false unless pms[:dnf]

    install_fedora_snapd(pms)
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
  ok = run_retry(2, 5, "dnf", "install", "-y", free_url, nonfree_url)
  unless ok
    say "  Versioned RPM Fusion RPMs failed for Fedora #{fed_ver}; trying Rawhide release RPMs..."
    raw_free = "https://download1.rpmfusion.org/free/fedora/rpmfusion-free-release-rawhide.noarch.rpm"
    raw_nonfree = "https://download1.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-rawhide.noarch.rpm"
    ok = run_retry(2, 5, "dnf", "install", "-y", raw_free, raw_nonfree)
  end
  ok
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
  return nil unless s.match?(/\bnvidia\b/i) || s.include?("0x10de") || s.include?("[10de:")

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

def limine_config_paths
  %w[
    /etc/default/limine
    /boot/limine.conf
    /boot/limine/limine.conf
    /boot/efi/limine.conf
    /boot/efi/EFI/limine/limine.conf
    /efi/limine.conf
    /efi/EFI/limine/limine.conf
    /boot/limine.cfg
    /boot/limine/limine.cfg
  ].select { |p| File.file?(p) }
end

# check if ibt=off is already in bootloader config
def ibt_off_present?
  grub_d = Dir.exist?("/etc/default/grub.d") ? Dir.glob("/etc/default/grub.d/*.cfg").sort : []
  grub_default = File.exist?("/etc/default/grub") ? ["/etc/default/grub"] : []
  entries = %w[/boot/loader/entries /boot/efi/loader/entries /efi/loader/entries]
              .flat_map { |d| Dir.exist?(d) ? Dir.glob(File.join(d, "*.conf")).sort : [] }

  (grub_d + grub_default + entries + limine_config_paths).any? do |path|
    raw = File.read(path) rescue nil
    next false unless raw

    raw.lines.any? do |line|
      stripped = line.sub(/#.*\z/, "").strip
      next false if stripped.empty?

      stripped.split(/[\s"']+/).include?("ibt=off")
    end
  end
end

# add ibt=off to grub, systemd-boot, or limine if needed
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

  if File.file?("/etc/default/limine")
    raw = File.read("/etc/default/limine") rescue ""
    addition = "\nKERNEL_CMDLINE[default]+=\" #{flag}\"\n"
    if write_root_file("/etc/default/limine", raw + addition)
      say "  Added #{flag} to /etc/default/limine."
      run_priv_logged("limine-update") if which("limine-update")
      updated_any = true
    end
  else
    limine_config_paths.each do |cfg_path|
      raw = File.read(cfg_path) rescue nil
      next unless raw

      changed = false
      new_lines = raw.lines.map do |line|
        if line.match?(/^\s*(?:cmdline:|kernel_cmdline=)/i) && !line.split(/[\s"']+/).include?(flag)
          changed = true
          line = "#{line.sub(/\s+\z/, '')} #{flag}\n"
        end
        line
      end

      if changed && write_root_file(cfg_path, new_lines.join)
        say "  Added #{flag} to Limine config #{cfg_path}."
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
  has_igpu = gpus.any? { |g| g.match?(/\b(intel|amd|ati|radeon)\b/i) || ["0x8086", "0x1002", "[8086:", "[1002:"].any? { |v| g.include?(v) } }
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

  if systemd_available? && !system("systemctl", "is-active", "--quiet", "snapd.socket", out: File::NULL, err: File::NULL)
    run_priv_logged("systemctl", "enable", "--now", "snapd.socket")
    run_priv_logged("snap", "wait", "system", "seed.loaded") if which("snap")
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

# back up and regenerate grub or limine config if available
def do_bootloader
  backup_config_file("/etc/default/grub")
  backup_config_file("/boot/grub/grub.cfg")
  backup_config_file("/boot/grub2/grub.cfg")
  limine_cfgs = limine_config_paths
  limine_cfgs.each { |p| backup_config_file(p) }

  if which("limine-update")
    run_priv_logged("limine-update")
  elsif which("update-grub")
    run_priv_logged("update-grub")
  elsif which("grub-mkconfig") && File.directory?("/boot/grub")
    run_priv_logged("grub-mkconfig", "-o", "/boot/grub/grub.cfg")
  elsif which("grub2-mkconfig")
    cfg = File.directory?("/boot/grub2") ? "/boot/grub2/grub.cfg" : "/boot/efi/EFI/fedora/grub.cfg"
    run_priv_logged("grub2-mkconfig", "-o", cfg)
  elsif !limine_cfgs.empty?
    say "  Limine config backed up (#{limine_cfgs.join(', ')}); no separate regeneration command required."
    true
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

BASH_HISTORY_MODES = [
  { key: :alphabetical, label: "Alphabetical unique sort (sort -u)" },
  { key: :chronological, label: "Chronological order with deduplication (awk '!seen[$0]++')" }
].freeze

def select_bash_history_mode
  choice = select_one_option(BASH_HISTORY_MODES, title: "Select Bash History Sort Order")
  choice ? choice[:key] : nil
end

# sort and deduplicate ~/.bash_history using curses choice (alphabetical vs chronological)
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
  Curses.stdscr.keypad(true)
  Curses.refresh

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
    win.addstr("System Maintenance Selection (Categories A / B / C - rev #{SCRIPT_REVISION})"[0, width])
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

    chosen_count = selected.count(true)
    status_y = [list_start_y + visible_slice.length + 1, max_y - 2].min
    range_hint = if rows.length > visible_rows
                   " (row #{scroll_offset + 1}-#{[scroll_offset + visible_slice.length, rows.length].min}/#{rows.length})"
                 else
                   ""
                 end
    win.setpos(status_y, 2)
    win.addstr("Selected: #{chosen_count}/#{steps.length}#{range_hint}  |  Log dir: #{File.basename(LOGS_DIR)}"[0, width])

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
  { category: cat_a, default_selected: true, title: "Bash history sort (curses)", fn: -> { do_bash_history_sort } },

  # setup tasks
  { category: cat_b, default_selected: false, title: "pip updates (user/system/both)", fn: -> { do_pip_updates(distro, pms) } },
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
  { category: cat_c, default_selected: false, title: "Aggressive log cleanup", fn: -> { do_logs(distro, pms) } },
  { category: cat_c, default_selected: false, title: "BleachBit / CCleaner cleanup (curses)", fn: -> { do_bleachbit_cleanup(distro, pms) } },
  { category: cat_c, default_selected: false, title: "SMART readouts (curses drive picker)", fn: -> { do_smart_readouts(distro, pms) } },
  { category: cat_c, default_selected: false, title: "Filesystem defragmentation (ext4/btrfs/xfs, SSD guard)", fn: -> { do_fs_defrag(distro, pms) } },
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

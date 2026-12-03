#!/usr/bin/env ruby

# Resolve symlinks so this works when bin/jarvis is linked or run from anywhere
JARVIS_ROOT = File.expand_path("..", File.dirname(File.realpath(__FILE__)))
ENV['BUNDLE_GEMFILE'] ||= File.join(JARVIS_ROOT, "Gemfile")

require 'bundler'
require 'yaml'

Bundler.require(:default)

$pastel = Pastel.new

module Jarvis

  module OutputHelpers

    def print_line(msg, color = :green)
      puts $pastel.send(color.to_sym, msg)
    end

    def print_error(msg, color = :red)
      puts $pastel.send(color.to_sym, msg)
    end
  end

  module CommandHelpers

    def run_secure_connect_command(type, server, user)
      ip = Jarvis.config['servers'][server]

      if ip.nil?
        print_error "#{server}: server not found in the list"
        exit(1)
      end

      command = "#{type} #{user}@#{ip}"

      begin
        print_line "Running: #{command} use Password: #{Jarvis.config['dev_password']} for dev"
        system(command)
      rescue => ex
        print_error ex.message
      end
    end

    # Run a shell script from the scripts/ directory, passing its exit status through.
    def run_script(name, *args)
      path = File.join(JARVIS_ROOT, "scripts", name)
      unless File.executable?(path)
        print_error "Script not found or not executable: #{path}"
        exit(1)
      end
      exit(1) unless system(path, *args)
    end

    # Run a command, capturing stdout+stderr. Kills it after `timeout` seconds.
    # Returns [output, success, timed_out].
    def capture_with_timeout(command, timeout)
      output = +""
      reader, writer = IO.pipe
      pid = Process.spawn(*command, in: File::NULL, out: writer, err: writer, pgroup: true)
      writer.close
      timed_out = false
      deadline = Time.now + timeout

      loop do
        remaining = deadline - Time.now
        if remaining <= 0
          timed_out = true
          break
        end
        break unless IO.select([reader], nil, nil, remaining)
        chunk = reader.read_nonblock(4096, exception: false)
        break if chunk.nil?
        output << chunk unless chunk == :wait_readable
      end

      if timed_out
        Process.kill("KILL", -pid) rescue nil
      end
      _, status = Process.wait2(pid)
      reader.close
      [output, !timed_out && status.success?, timed_out]
    end

    # Turn nc/telnet error output into a short human-readable reason.
    def connection_failure_reason(output, timed_out, timeout)
      case output
      when /refused/i
        "connection refused (host is reachable but nothing is listening on that port)"
      when /not known|nodename nor servname|could not resolve|unknown host|name resolution|no address associated/i
        "could not resolve host name"
      when /no route to host/i
        "no route to host"
      when /network is unreachable/i
        "network is unreachable"
      when /timed out|timeout/i
        "connection timed out after #{timeout}s (port may be filtered by a firewall)"
      else
        if timed_out
          "connection timed out after #{timeout}s (port may be filtered by a firewall)"
        else
          detail = output.strip.lines.last.to_s.strip
          detail.empty? ? "unknown error" : detail
        end
      end
    end

    def histogram(label, n, max=100)
      max = max < 100 ? 100 : max
      count = (n/max.to_f)*100
      count = 1 if count < 1
      str = "*" * count
      [label, n, "#{str} #{n}"].join("\t")
    end
  end

  class Jarvis < Thor
    # Exit with status 1 (not 0) on usage errors such as missing arguments.
    def self.exit_on_failure?
      true
    end

    def self.config
      @config ||= YAML.load(File.read(File.join(JARVIS_ROOT, "config.yml")))
    end

    # Thor 0.19 re-wraps long_desc and collapses whitespace; print it verbatim
    # so aligned tables and examples in command help stay readable.
    def self.command_help(shell, command_name)
      def shell.print_wrapped(message, options = {})
        indent = " " * options.fetch(:indent, 0)
        stdout.puts message.lines.map { |l| l.strip.empty? ? "" : indent + l.rstrip }.join("\n")
      end
      super
    end

    no_commands do
      include OutputHelpers
      include CommandHelpers
    end

    desc "hello", "Say hello to Jarvis"
    long_desc <<~LONGDESC
      Print a greeting and show a short demo progress bar (about 5 seconds).
      Handy for checking that Jarvis and its gems are installed and working.

      Example:
        $ jarvis hello
    LONGDESC
    def hello
      print_line "Hello! Jarvis at your service. Need some help? Just call help.", :yellow
      progress = ProgressBar.create
      50.times { progress.increment; sleep 0.1 }
    end

    desc "servers", "List servers"
    long_desc <<~LONGDESC
      Print a table of the servers known to Jarvis, with their names and IPs.

      Servers are read from the `servers` map in config.yml (in the Jarvis
      root directory), for example:

        servers:
          web1: 10.0.0.11
          db1:  10.0.0.21

      The names in this table are what `jarvis ssh` and `jarvis sftp` accept.

      Example:
        $ jarvis servers
    LONGDESC
    def servers
      require 'terminal-table'
      rows = Jarvis.config['servers'].to_a
      table = Terminal::Table.new(:title => "Server List", :headings => ['Name', 'IP'], :rows => rows)
      table.align_column(1, :right)
      puts table
    end

    desc "ssh SERVER [USER]", "SSH to a server (default user: dev)"
    long_desc <<~LONGDESC
      Open an SSH session to a server listed in config.yml.

      Arguments:
        SERVER   Server name from the `servers` map in config.yml
                 (run `jarvis servers` to see them)
        USER     Remote user to log in as (default: dev)

      Jarvis looks up the server's IP, prints the command it runs together
      with the `dev_password` value from config.yml, then runs
      `ssh USER@IP`. If SERVER is not in config.yml, Jarvis exits with
      status 1.

      Examples:
        $ jarvis ssh web1              # ssh dev@<web1 ip>
        $ jarvis ssh web1 root         # ssh root@<web1 ip>
    LONGDESC
    def ssh(server, user='dev')
      run_secure_connect_command("ssh", server, user)
    end

    desc "sftp SERVER [USER]", "SFTP to a server (default user: dev)"
    long_desc <<~LONGDESC
      Open an SFTP session to a server listed in config.yml.

      Arguments:
        SERVER   Server name from the `servers` map in config.yml
                 (run `jarvis servers` to see them)
        USER     Remote user to log in as (default: dev)

      Works like `jarvis ssh`: Jarvis looks up the IP, prints the command
      with the `dev_password` value from config.yml, then runs
      `sftp USER@IP`. If SERVER is not in config.yml, Jarvis exits with
      status 1.

      Examples:
        $ jarvis sftp web1             # sftp dev@<web1 ip>
        $ jarvis sftp db1 deploy       # sftp deploy@<db1 ip>
    LONGDESC
    def sftp(server, user='dev')
      run_secure_connect_command("sftp", server, user)
    end

    desc "start SERVICE", "Start a service (server, mongodb, redis, vm)"
    long_desc <<~LONGDESC
      Start a local service. SERVICE is one of:

        server        Static HTTP server for the current directory on
                      port 5000 (ruby -run -e httpd -- -p 5000 .)
        mongodb       MongoDB daemon in the background, with journaling
                      and logging to /dev/null
        redis         Redis using ~/.env/conf/redis.conf
        vm, tm        The `turingmachine` VirtualBox VM, headless

      Any other name prints a message and does nothing.

      Examples:
        $ jarvis start server          # then open http://localhost:5000
        $ jarvis start redis
        $ jarvis start vm
    LONGDESC
    def start(name)
      case name
      when 'server' then
        command = "ruby -run -e httpd -- -p 5000 ."
        print_line "Running #{command}"
        system(command)
      when 'mongodb' then
        command = "mongod --journal --fork --logpath=/dev/null"
        print_line "Starting mongodb server"
        print_line "Running #{command}"
        system(command)
      when 'redis'
        command = "redis-server ~/.env/conf/redis.conf"
        print_line "Starting redis server"
        print_line "Running #{command}"
        system(command)
      when 'vm', 'tm'
        command = "VBoxManage startvm turingmachine --type headless"
        print_line "Starting VirtualBox loading turingmachine"
        print_line "Running #{command}"
        system(command)
      else
        print_line "Teach me how to start #{name}, I will do it next time."
      end
    end

    desc "scan HOSTNAME [RANGE]", "Scan a host or subnet with nmap"
    long_desc <<~LONGDESC
      Ping-scan a host or subnet with nmap to see which hosts are up
      (runs `nmap -n -sP HOSTNAME/RANGE`; no port scan, no DNS lookup).

      Arguments:
        HOSTNAME   Host or network address, e.g. 192.168.1.0
        RANGE      CIDR prefix length, e.g. 24 for a /24 subnet
                   (default: 0)

      Warning: RANGE defaults to 0, which means HOSTNAME/0, the entire
      IPv4 address space. Always pass a RANGE: 32 for a single host,
      24 for a typical home or office subnet.

      Requires nmap to be installed.

      Examples:
        $ jarvis scan 192.168.1.0 24   # scan 192.168.1.0-255
        $ jarvis scan 10.0.0.5 32      # check a single host
    LONGDESC
    def scan(hostname, range=0)
      command = "nmap -n -sP #{hostname}/#{range}"
      system(command)
    end

    desc "list_local_open_ports", "List local ports with open connections (netstat)"
    long_desc <<~LONGDESC
      Run scripts/list_local_open_ports, which reads `netstat -n` and prints
      the unique local port numbers of TCP/UDP connections, sorted.

      Note: the script only keeps ports of 1 to 3 digits, so ports 1000 and
      above are not shown.

      Example:
        $ jarvis list_local_open_ports
    LONGDESC
    def list_local_open_ports
      run_script("list_local_open_ports")
    end

    desc "list_foreign_connected_ips", "List remote addresses this machine is connected to (netstat)"
    long_desc <<~LONGDESC
      Run scripts/list_foreign_connected_ips, which reads `netstat -n` and
      prints the unique foreign (remote) addresses of TCP/UDP connections.

      Example:
        $ jarvis list_foreign_connected_ips
    LONGDESC
    def list_foreign_connected_ips
      run_script("list_foreign_connected_ips")
    end

    desc "scanip HOST [NMAP_ARGS...]", "Aggressive nmap scan of a host (nmap -A -Pn)"
    long_desc <<~LONGDESC
      Run scripts/scanip, which runs `nmap -A -Pn HOST [NMAP_ARGS...]`:
      OS and version detection, default scripts and traceroute, skipping
      host discovery (treats the host as up).

      Any extra arguments after HOST are passed straight to nmap.
      Requires nmap (brew install nmap / sudo apt-get install nmap).

      For a quick "which hosts are up" ping scan of a subnet, use
      `jarvis scan` instead.

      Examples:
        $ jarvis scanip 192.168.1.10
        $ jarvis scanip example.com -p 80,443
    LONGDESC
    def scanip(*args)
      run_script("scanip", *args)
    end

    desc "scanwifi", "List nearby Wi-Fi networks"
    long_desc <<~LONGDESC
      Run scripts/scanwifi, which lists nearby Wi-Fi networks.

        macOS   system_profiler SPAirPortDataType (Other Local Wi-Fi
                Networks section). Network names show as <redacted>
                unless the terminal app has Location Services access.
        Linux   sudo iw dev <first wireless interface> scan

      Example:
        $ jarvis scanwifi
    LONGDESC
    def scanwifi
      run_script("scanwifi")
    end

    desc "telnet HOST PORT", "Check whether a TCP port on a host accepts connections (nc or telnet)"
    long_desc <<~LONGDESC
      Try to open a TCP connection to HOST on PORT and report whether it
      worked. Nothing is sent; the connection is closed straight away.

      Uses nc when it is installed (runs `nc -z -v`), otherwise telnet.
      If neither is available, Jarvis exits with status 1.

      On failure Jarvis prints the reason, for example:
        connection refused     host is up, nothing listening on the port
        timed out              no answer, often a firewall dropping traffic
        could not resolve      the host name does not exist
        no route to host       the network path to the host is broken

      Exit status is 0 when the port is reachable, 1 otherwise, so it can
      be used in scripts.

      Options:
        -t, --timeout SECONDS  How long to wait for a connection (default: 5)

      Examples:
        $ jarvis telnet example.com 443
        $ jarvis telnet 10.0.0.21 5432 -t 2
    LONGDESC
    method_option :timeout, aliases: "-t", type: :numeric, default: 5, desc: "Seconds to wait for a connection"
    def telnet(host, port)
      unless port =~ /\A\d+\z/ && port.to_i.between?(1, 65535)
        print_error "Invalid port '#{port}': must be a number between 1 and 65535"
        exit(1)
      end

      timeout = options[:timeout].to_i
      if timeout <= 0
        print_error "Timeout must be a positive number of seconds"
        exit(1)
      end

      tool = %w[nc telnet].find { |t| system("command -v #{t} > /dev/null 2>&1") }
      if tool.nil?
        print_error "Neither nc nor telnet is installed. Install one, e.g. brew install telnet / sudo apt-get install netcat-openbsd"
        exit(1)
      end

      print_line "Checking #{host}:#{port} using #{tool} (timeout #{timeout}s)...", :yellow

      if tool == "nc"
        command = ["nc", "-z", "-v", "-w", timeout.to_s]
        command += ["-G", timeout.to_s] if RUBY_PLATFORM =~ /darwin/ # macOS nc: -G sets the connect timeout
        command += [host, port]
        output, success, timed_out = capture_with_timeout(command, timeout + 1)
      else
        # telnet is interactive: with stdin at EOF it connects, prints
        # "Connected to ...", then exits. Exit status is unreliable, so parse output.
        output, _, timed_out = capture_with_timeout(["telnet", host, port], timeout)
        success = output =~ /^Connected to /
      end

      if success
        print_line "Success: #{host} is accepting connections on port #{port}"
      else
        print_error "Failed: cannot connect to #{host} on port #{port}: #{connection_failure_reason(output, timed_out, timeout)}"
        exit(1)
      end
    end

    desc "commits", "View commit histogram by date"
    long_desc <<~LONGDESC
      Show how many commits were made on each day in the git repository
      in the current directory, as a text histogram.

      The highest daily count is printed first, then one line per day:
      date, count and a bar scaled to the busiest day. Must be run
      inside a git repository.

      Example:
        $ cd ~/projects/my-app && jarvis commits
    LONGDESC
    def commits
      command = 'git log --date=short | grep Date: | cut -d " " -f4 | uniq -c'
      result = IO.popen(command).read
      lines = result.split("\n")
      max = lines.map { |line| line.split.first.to_i }.max

      puts max

      lines.each do |line|
        label, count = line.split.reverse
        print_line histogram(label, count.to_i, max), :cyan
      end
    end

    desc "authors_commits", "View commit histogram by author"
    long_desc <<~LONGDESC
      Show how many commits each author has made in the git repository
      in the current directory, as a text histogram.

      Authors are identified by the part of their commit email before the
      @, turned into a readable name (e.g. john.doe@x.com becomes
      "John Doe"). Each line shows the name, the count and a bar scaled to
      the most active author. Must be run inside a git repository.

      Example:
        $ cd ~/projects/my-app && jarvis authors_commits
    LONGDESC
    def authors_commits
      command = 'git log | grep Author: |  cut -d "<" -f2 | cut -d "@" -f1 | sort | uniq -c'
      result = IO.popen(command).read
      lines = result.split("\n")
      max = lines.map { |line| line.split.first.to_i }.max

      to_name = Proc.new do |name|
        name.gsub(/\W/, " ").strip.split.map(&:capitalize).join(" ")
      end

      lines.each do |line|
        label, count = line.split.reverse
        print_line histogram(to_name.call(label).ljust(30), count.to_i, max), :cyan
      end
    end

    desc "key", "Generate a random key (default length: 16, letters + digits)"
    long_desc <<~LONGDESC
      Generate a cryptographically secure random key using Ruby's SecureRandom.
      The key is printed to stdout, so it can be piped or captured.

      Character sets:
        (default)                 a-z A-Z 0-9
        -a, --only-ascii          a-z A-Z only (no digits)
        -s, --with-special-char   adds !@#$%^&*()-_=+[]{};:,.<>?/~

      --only-ascii and --with-special-char can be combined to get letters
      plus special characters, without digits.

      Examples:
        $ jarvis key                   # 16 chars, letters + digits
        $ jarvis key -l 32             # 32 chars, letters + digits
        $ jarvis key --only-ascii      # 16 chars, letters only
        $ jarvis key -s                # letters, digits and special chars
        $ jarvis key -l 24 -a -s       # 24 chars, letters + special chars
        $ jarvis key | pbcopy          # copy a key to the clipboard

      Length must be a positive integer; otherwise Jarvis exits with status 1.
    LONGDESC
    method_option :length, aliases: "-l", type: :numeric, default: 16, desc: "Length of the key"
    method_option :only_ascii, aliases: "-a", type: :boolean, default: false, desc: "Use only ASCII letters (a-z, A-Z), no digits"
    method_option :with_special_char, aliases: "-s", type: :boolean, default: false, desc: "Include special characters (!@#$%^&* etc.)"
    def key
      require 'securerandom'

      length = options[:length].to_i
      if length <= 0
        print_error "Length must be a positive number"
        exit(1)
      end

      letters  = [*'a'..'z', *'A'..'Z']
      digits   = [*'0'..'9']
      specials = "!@#$%^&*()-_=+[]{};:,.<>?/~".chars

      charset = options[:only_ascii] ? letters : letters + digits
      charset += specials if options[:with_special_char]

      key = Array.new(length) { charset[SecureRandom.random_number(charset.size)] }.join
      puts key
    end

    desc "bulk_rename PREFIX FILES...", "Rename files in bulk to PREFIX + sequential number"
    long_desc <<~LONGDESC
      Rename a list of files to PREFIX followed by a sequential number,
      keeping each file's extension and directory. Files are sorted by
      name before numbering.

      Numbers start at the smallest power of ten that gives every file a
      number with the same number of digits, so names sort correctly:

        up to 9 files     PREFIX10 .. PREFIX18
        10 to 99 files    PREFIX100 .. PREFIX198
        100 to 999 files  PREFIX1000 .. PREFIX1998

      Jarvis checks the whole list first and renames nothing if a file is
      missing, two files would get the same new name, or a new name already
      exists (unless that file is itself being renamed). Then it exits with
      status 1.

      Examples:
        $ jarvis bulk_rename holiday_ *.jpg     # holiday_10.jpg, holiday_11.jpg, ...
        $ jarvis bulk_rename img -n *.png       # preview, don't rename
    LONGDESC
    method_option :dry_run, aliases: "-n", type: :boolean, default: false, desc: "Show what would be renamed without renaming"
    def bulk_rename(prefix, *files)
      if files.empty?
        print_error "No files given. Usage: jarvis bulk_rename PREFIX FILES..."
        exit(1)
      end

      files = files.uniq.sort
      missing = files.reject { |f| File.file?(f) }
      unless missing.empty?
        print_error "Not found or not a regular file: #{missing.join(', ')}"
        exit(1)
      end

      base = 10 ** files.size.to_s.length

      plan = files.each_with_index.map do |file, i|
        target = File.join(File.dirname(file), "#{prefix}#{base + i}#{File.extname(file)}")
        [file, target.sub(%r{\A\./}, "")]
      end

      targets = plan.map(&:last)
      sources = plan.map { |src, _| File.expand_path(src) }
      dupes = targets.group_by(&:itself).select { |_, v| v.size > 1 }.keys
      clashes = targets.select { |t| File.exist?(t) && !sources.include?(File.expand_path(t)) }
      unless dupes.empty? && clashes.empty?
        print_error "Refusing to rename, these names would collide: #{(dupes + clashes).uniq.join(', ')}"
        exit(1)
      end

      plan.each { |src, dst| print_line "#{src} -> #{dst}", options[:dry_run] ? :yellow : :green }
      return if options[:dry_run]

      # Two passes via temporary names so renames within the list (e.g. a10 -> a11) can't clobber each other.
      temps = plan.map do |src, _|
        tmp = File.join(File.dirname(src), ".jarvis_rename_#{Process.pid}_#{File.basename(src)}")
        File.rename(src, tmp)
        tmp
      end
      temps.zip(plan).each { |tmp, (_, dst)| File.rename(tmp, dst) }
    end

    desc "gen_rsa_key", "Generate a new RSA SSH key with ssh-keygen"
    long_desc <<~LONGDESC
      Generate a new RSA SSH key pair by running
      `ssh-keygen -t rsa -b BITS -C EMAIL` (plus `-f FILE` when given).

      The email is stored as the key's comment. When --email is not given,
      Jarvis uses `git config user.email`; if that is empty too, it exits
      with status 1.

      ssh-keygen asks where to save the key and for a passphrase. If the
      file already exists it asks before overwriting, but back up ~/.ssh
      first anyway.

      Examples:
        $ jarvis gen_rsa_key                          # email from git config
        $ jarvis gen_rsa_key -e me@example.com
        $ jarvis gen_rsa_key -b 2048 -f ~/.ssh/id_rsa_work
    LONGDESC
    method_option :email, aliases: "-e", type: :string, desc: "Email for the key comment (default: git config user.email)"
    method_option :bits, aliases: "-b", type: :numeric, default: 4096, desc: "Key size in bits"
    method_option :file, aliases: "-f", type: :string, desc: "Output key file (ssh-keygen asks if omitted)"
    def gen_rsa_key
      email = options[:email] || `git config user.email 2>/dev/null`.strip
      if email.empty?
        print_error "No email given and git config user.email is not set. Use --email."
        exit(1)
      end

      command = ["ssh-keygen", "-t", "rsa", "-b", options[:bits].to_i.to_s, "-C", email]
      command += ["-f", File.expand_path(options[:file])] if options[:file]

      print_line "Generating a new RSA key for #{email}", :yellow
      print_line "Make sure you have a backup of your ~/.ssh folder", :yellow
      print_line "Running: #{command.join(' ')}"
      exit(1) unless system(*command)
    end
  end
end

$PROGRAM_NAME = "jarvis" # shown in Thor's help output
Jarvis::Jarvis.start(ARGV)

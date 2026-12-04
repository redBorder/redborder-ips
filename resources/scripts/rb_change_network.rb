#!/usr/bin/env ruby

# Change the network configuration (interfaces, management interface and DNS)
# of an already configured/associated sensor, without running the whole setup
# wizard again (segments, IPMI and registration are not touched).
#
# After the change the sensor wakes up chef-client so its node in the manager
# gets the new IP (node['ipaddress']). The manager updates the sensor IP in
# its database with the UpdateSensorIpsJob delayed job.

require 'mrdialog'
require 'yaml'
require 'getopt/std'
require "#{ENV['RBLIB']}/rb_wiz_lib"
require "#{ENV['RBLIB']}/rb_config_utils.rb"

CONFFILE = "#{ENV['RBETC']}/rb_init_conf.yml" unless defined?(CONFFILE)
DIALOGRC = "#{ENV['RBETC']}/dialogrc"
ENV['DIALOGRC'] = DIALOGRC if File.exist?(DIALOGRC)

# Attempts (every 5 seconds) to reach the manager after the network restart
MANAGER_CHECK_RETRIES = 6
CHANGE_NETWORK_LOG = '/var/log/rb_change_network.log'

opt = Getopt::Std.getopts("fdh")

if opt["h"]
  puts "rb_change_network [-d] [-f]"
  puts "    -d  -> change only the DNS servers"
  puts "    -f  -> force execution in non local tty"
  exit 0
end

def msgbox(title, text, height = 0, width = 0)
  dialog = MRDialog.new
  dialog.clear = true
  dialog.title = title
  dialog.msgbox(text, height, width)
end

def yesno(title, text)
  dialog = MRDialog.new
  dialog.clear = true
  dialog.title = title
  dialog.yesno(text, 0, 0)
end

def cancel_change_network
  msgbox("Network change cancelled", <<EOF, 11, 45)

The network change has been cancelled.

No changes have been applied.

EOF
  exit(1)
end

def local_tty_warning
  msgbox("Network change cancelled", <<EOF, 12, 50)

This device must be configured under local tty.

Changing the network from a remote session may
leave you without access to the sensor. Execute it
again in a local tty or use -f to force it.

EOF
  exit(1)
end

def describe_network(interfaces, management_interface, dns)
  text = ""
  unless interfaces.nil? || interfaces.empty?
    text += "- Networking:\n"
    interfaces.each do |i|
      text += "    #{i['device']}: #{i['mode']}"
      if i['mode'] == 'static'
        text += " #{i['ip']}/#{i['netmask']}"
        text += " gw #{i['gateway']}" unless i['gateway'].nil? || i['gateway'].to_s.empty?
      end
      text += "\n"
    end
  end
  text += "\n- Management Interface: #{management_interface || 'not set'}\n"
  text += "\n- DNS: #{dns.nil? || dns.empty? ? 'not set' : dns.join(', ')}\n"
  text
end

unless Process.uid == 0
  puts "[!] Error: this script must be executed as root"
  exit 1
end

local_tty_warning unless Config_utils.is_local_tty || opt["f"]

dns_only = !opt["d"].nil?

init_conf = YAML.load_file(CONFFILE) rescue nil
if init_conf.nil? || init_conf['network'].nil?
  msgbox("Network change cancelled", <<EOF, 12, 50)

There is no network configuration in
#{CONFFILE}.

Please, run the setup wizard (rbcli setup wizard)
to configure this sensor.

EOF
  exit(1)
end

puts "\033]0;redborder - change network\007"

segments = init_conf['segments'] || []
segment_ports = segments.flat_map { |s| s['ports'] || [] }

old_network = init_conf['network']
old_interfaces = (old_network['interfaces'] || []).reject { |i| segment_ports.include?(i['device']) }
old_management = old_network['management_interface']
# Older proxy setups do not store it: use the interface with the default route
old_management ||= old_interfaces.map { |i| i['device'] }.find { |d| Config_utils.has_default_route?(d) rescue false }
old_dns = old_network['dns']

new_interfaces = old_interfaces
new_management = old_management
new_dns = old_dns

######################
# INTRO              #
######################
text = <<EOF

This wizard lets you change the network configuration of this
sensor: #{dns_only ? 'DNS servers' : 'IP addresses, management interface and DNS servers'}.

Segments, IPMI and the sensor registration are not modified.

Current configuration:

#{describe_network(old_interfaces, old_management, old_dns)}
The network will be restarted to apply the changes.

Would you like to continue?

EOF
cancel_change_network unless yesno("Change network configuration", text)

##########################
# NETWORK CONFIGURATION  #
##########################
unless dns_only
  preload = old_interfaces
  loop do
    netconf = NetConf.new
    netconf.segments = segments if netconf.respond_to?(:segments=) # IPS/intrusion only
    netconf.load_interfaces(preload)
    netconf.doit
    cancel_change_network if netconf.cancel

    new_interfaces = netconf.conf.reject { |i| segment_ports.include?(i['device']) }
    cancel_change_network if new_interfaces.empty?

    # Check that new static IPs are not already in use. Otherwise ifup refuses
    # to bring up the interface and the change would be rolled back.
    puts "Checking that the new IP addresses are not in use..."
    conflicts = new_interfaces.filter_map do |i|
      next unless i['mode'] == 'static' && i['ip']
      next if i['ip'] == Config_utils.get_ipv4_network(i['device'])[:ip] # its current IP
      mac = Config_utils.ip_in_use_by(i['ip'], i['device'])
      "    #{i['device']}: #{i['ip']} is used by #{mac}" if mac
    end
    break if conflicts.empty?

    msgbox("ERROR: IP address already in use", <<EOF)

The following IP addresses are already in use by other hosts:

#{conflicts.join("\n")}

Please, choose a different IP address.

EOF
    preload = new_interfaces
  end

  # Management interface: it is the only one with the default route, so its IP
  # is the one reported to the manager.
  devices = new_interfaces.map { |i| i['device'] }
  if devices.size == 1
    new_management = devices.first
  else
    # current management interface first, so it is the default option
    devices = devices.partition { |d| d == old_management }.flatten
    items = devices.map do |d|
      iface = new_interfaces.find { |i| i['device'] == d }
      desc = iface['mode'] == 'static' ? "static #{iface['ip']}" : 'dhcp'
      desc += ' (current)' if d == old_management
      [d, desc]
    end
    dialog = MRDialog.new
    dialog.clear = true
    dialog.title = "Select Management Interface"
    new_management = dialog.menu(<<EOF, items, 0, 0, 0)

Please select the management interface. It will hold the default
route and its IP will be the one used to reach the manager.

EOF
    cancel_change_network if new_management.nil? || new_management.empty?
  end

  mgmt = new_interfaces.find { |i| i['device'] == new_management }
  if mgmt['mode'] == 'static' && (mgmt['gateway'].nil? || mgmt['gateway'].to_s.empty?)
    text = <<EOF

The management interface #{new_management} has no gateway configured.

Without a default route the sensor may not reach the manager and the
manager will not get the new IP. Do you want to continue anyway?

EOF
    cancel_change_network unless yesno("Warning: no gateway", text)
  end
end

##########################
# DNS CONFIGURATION      #
##########################
configure_dns = dns_only || yesno("Configure DNS", <<EOF)

Do you want to change the DNS servers?

If you get the DNS servers via DHCP, you should say 'No'.

EOF

if configure_dns
  dnsconf = DNSConf.new
  dnsconf.doit
  cancel_change_network if dnsconf.cancel
  new_dns = dnsconf.conf
end

##########################
# CONFIRM                #
##########################
if new_interfaces == old_interfaces && new_management == old_management && new_dns == old_dns
  msgbox("No changes", "\nThe configuration has not changed. Nothing to do.\n", 8, 50)
  exit 0
end

text = <<EOF

Current configuration:

#{describe_network(old_interfaces, old_management, old_dns)}
New configuration:

#{describe_network(new_interfaces, new_management, new_dns)}
The network will be restarted. Is this configuration ok?

EOF
cancel_change_network unless yesno("Confirm configuration", text)

##########################
# APPLY                  #
##########################
# Applies the configuration, checks connectivity, restores the backup if it
# fails, and saves rb_init_conf.yml. Returns true if the new configuration is
# kept. With interactive = false (remote session) it never opens a dialog,
# because the session is expected to be lost when the IP changes.
def apply_changes(ctx, interactive)
  associated = Config_utils.sensor_associated?

  puts "Saving current network configuration..."
  backup_dir = Config_utils.backup_network_config
  puts "  backup stored in #{backup_dir}"

  begin
    Config_utils.write_dns_config(ctx[:new_dns]) if ctx[:new_dns] != ctx[:old_dns] && !ctx[:new_dns].nil?
    Config_utils.write_interfaces_config(ctx[:new_interfaces], ctx[:new_management]) unless ctx[:dns_only]
  rescue ArgumentError => e
    puts "[!] Error: #{e.message}. Restoring previous configuration..."
    Config_utils.restore_network_config(backup_dir)
    return false
  end

  puts "Restarting the network..."
  Config_utils.restart_network

  puts "Checking connectivity..."
  ok = false
  if associated
    MANAGER_CHECK_RETRIES.times do |n|
      ok = Config_utils.manager_reachable?
      break if ok
      puts "  manager not reachable yet (#{n + 1}/#{MANAGER_CHECK_RETRIES})"
      sleep 5
    end
  else
    ok = Config_utils.has_default_route?(ctx[:new_management]) rescue false
  end

  unless ok
    check = associated ? "The manager (chef server) is not reachable" : "There is no default route through #{ctx[:new_management]}"
    puts "[!] #{check} with the new configuration."
    restore = true
    if interactive
      restore = yesno("Connectivity check failed", <<EOF)

#{check} with the new configuration.

Do you want to restore the previous network configuration?

EOF
      system('clear')
    end
    if restore
      puts "Restoring previous network configuration..."
      Config_utils.restore_network_config(backup_dir)
      puts "Previous network configuration restored. No changes have been applied."
      return false
    end
    puts "[!] Keeping the new configuration although the connectivity check failed."
  end

  # Save rb_init_conf.yml
  init_conf = ctx[:init_conf]
  unless ctx[:dns_only]
    # keep the interfaces that belong to segments as they were
    segment_interfaces = (init_conf['network']['interfaces'] || []).select { |i| ctx[:segment_ports].include?(i['device']) }
    init_conf['network']['interfaces'] = ctx[:new_interfaces] + segment_interfaces
    init_conf['network']['management_interface'] = ctx[:new_management]
  end
  init_conf['network']['dns'] = ctx[:new_dns] unless ctx[:new_dns].nil?
  File.open(CONFFILE, 'w') { |f| f.write init_conf.to_yaml }

  if associated
    puts "Waking up chef-client to report the new IP to the manager..."
    system("#{ENV['RBBIN']}/rb_wakeup_chef.sh")
  end
  puts "Network change completed."
  true
end

ctx = {
  init_conf: init_conf, dns_only: dns_only, segment_ports: segment_ports,
  old_dns: old_dns, new_dns: new_dns,
  new_interfaces: new_interfaces, new_management: new_management
}

interactive = Config_utils.is_local_tty

if interactive
  system('clear')
  ok = apply_changes(ctx, true)
else
  # Remote session (-f): the SSH session is lost when the IP changes, so the
  # changes are applied by a child detached from the terminal (it survives the
  # SIGHUP) that logs to LOGFILE. The parent shows the log while it can.
  new_ip = (new_interfaces.find { |i| i['device'] == new_management } || {})['ip']
  text = <<EOF

You are running this from a remote session.

If the IP you are connected to changes, the session will be lost.
The change goes on in background and, if the manager is not
reachable with the new configuration, the previous one is
restored automatically in about #{MANAGER_CHECK_RETRIES * 5 + 30} seconds.

#{new_ip ? "Reconnect to #{new_ip} if the IP has changed.\n" : ''}Progress is logged in #{CHANGE_NETWORK_LOG}

Do you want to apply the changes?

EOF
  cancel_change_network unless yesno("Remote session", text)
  system('clear')

  File.write(CHANGE_NETWORK_LOG, "#{Time.now} rb_change_network started\n")
  pid = fork do
    Process.setsid
    Signal.trap('HUP', 'IGNORE')
    $stdin.reopen('/dev/null')
    $stdout.reopen(CHANGE_NETWORK_LOG, 'a')
    $stderr.reopen($stdout)
    $stdout.sync = true
    exit!(apply_changes(ctx, false) ? 0 : 1)
  end

  # Follow the log until the child finishes (or this session dies)
  status = nil
  File.open(CHANGE_NETWORK_LOG) do |log|
    loop do
      while (line = log.gets)
        print line
      end
      break if status
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      sleep 1 unless status
    end
  end
  ok = status.success?
end

exit 1 unless ok

if interactive
  text = "\nThe network configuration has been applied.\n\n"
  text += describe_network(new_interfaces, new_management, new_dns)
  if Config_utils.sensor_associated? && !dns_only
    text += <<EOF

The manager updates the sensor IP periodically (job "Update Sensor IPs",
every hour). It can be forced from the manager web interface, in the Jobs
menu.
EOF
  end
  msgbox("Network change completed", text)
elsif Config_utils.sensor_associated? && !dns_only
  puts "The manager will update the sensor IP with the \"Update Sensor IPs\" job (every hour)."
end

## vim:ts=2:sw=2:expandtab:ai:nowrap:formatoptions=croqln:

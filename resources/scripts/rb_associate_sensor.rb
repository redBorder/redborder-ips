#!/usr/bin/env ruby

#######################################################################
## Copyright (c) 2014 ENEO Tecnología S.L.
## This file is part of redBorder.
## redBorder is free software: you can redistribute it and/or modify
## it under the terms of the GNU Affero General Public License License as published by
## the Free Software Foundation, either version 3 of the License, or
## (at your option) any later version.
## redBorder is distributed in the hope that it will be useful,
## but WITHOUT ANY WARRANTY; without even the implied warranty of
## MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
## GNU Affero General Public License License for more details.
## You should have received a copy of the GNU Affero General Public License License
## along with redBorder. If not, see <http://www.gnu.org/licenses/>.
########################################################################

require 'fileutils'
require 'json'
require "socket"
require "getopt/std"
require 'net/http'
require File.join(ENV['RBLIB'] || '/usr/lib/redborder/lib', 'rb_manager_tls')

def usage
  printf "Usage: rb_associate_sensor.rb -u username -p password -i ipaddress -m ip_manager [-F manager_fingerprint]\n"
  exit 1
end


opt = Getopt::Std.getopts("u:p:i:m:F:h")

if opt["h"]
  usage
end

if opt["u"].nil? || opt["p"].nil? || opt["i"].nil? || opt['m'].nil?
  usage
end

client_name = Socket.gethostname.split(".").first

# Nothing is sent if the certificate of the manager is not the expected one
begin
  RbManagerTls.check!(opt['m'], opt['F'])
  http = RbManagerTls.http(opt['m'], opt['F'])
rescue RbManagerTls::Error => e
  puts e.message
  exit 1
end

path = '/sensors/associate.json'

data = { 'username' => opt['u'], 'password' => opt['p'], 'sensor_name' => client_name, 'ipaddress' => opt['i'] }

headers = {
  'Content-Type' => 'application/json'
}

resp, data = http.post(path, data.to_json, headers)

if resp.code != '200'
  puts resp.body
  exit 1
end

response_json = JSON.parse(resp.body)

# It's necessary to delete double quote from content files
client_api_key = response_json['client_api_key'].gsub("\"", '')
erchef_file_name = response_json['erchef_cert']['name']
erchef_file_content = response_json['erchef_cert']['content'].gsub("\"", '')

dir_paths = [
  '/etc/chef',
  '/root/.chef/trusted_certs',
  '/home/redborder/.chef/trusted_certs'
]

# Ensure dirs exist before saving
dir_paths.each do |path|
  FileUtils.mkdir_p(path) unless File.directory?(path)
end

# Create /etc/chef/client.pem file
File.open("/etc/chef/client.pem", "w+") do |f|
  client_api_key.split('\n').each do |l|
    f.puts l
  end
end

# Create /root/.chef/trusted_certs/*.crt
File.open("/root/.chef/trusted_certs/#{erchef_file_name}", "w+") do |f|
  erchef_file_content.split('\n').each do |l|
    f.puts l
  end
end

# Create /home/redborder/.chef/trusted_certs/*.crt
File.open("/home/redborder/.chef/trusted_certs/#{erchef_file_name}", "w+") do |f|
  erchef_file_content.split('\n').each do |l|
    f.puts l
  end
end

# CA of the manager. In its own file because chef only reads the first certificate of each one
FileUtils.rm_f('/etc/chef/trusted_certs/redborder-ca.crt')
if response_json['manager_ca']
  ca_content = response_json['manager_ca']['content'].gsub("\"", '').split('\n').join("\n")
  ['/etc/chef/trusted_certs', '/root/.chef/trusted_certs', '/home/redborder/.chef/trusted_certs'].each do |path|
    FileUtils.mkdir_p(path)
    File.write("#{path}/#{File.basename(response_json['manager_ca']['name'])}", "#{ca_content}\n")
  end
end

# Create /etc/chef/nodename file
File.open("/etc/chef/nodename", "w+") do |f|
  f.puts "rbips-#{response_json['sensor_id']}"
end

exit 0

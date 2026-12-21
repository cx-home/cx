#!/usr/bin/env ruby
# frozen_string_literal: true
#
# CX Ruby demo — Document Model, Streaming, CXPath, and Transform APIs.
#
# Run from repo root:
#   ruby lang/ruby/cxlib/examples/demo.rb
#
$LOAD_PATH.unshift File.expand_path('../../lib', __FILE__)
require 'cxlib'

CX_INPUT = <<~CX
  [config version='1.0' debug=false
    [server host=localhost port=8080]
    [database url='postgres://localhost/mydb' pool=10]
    [cache enabled=true ttl=300]
  ]
CX

puts "=== Document Model ===\n\n"

doc = CXLib.parse(CX_INPUT)

server = doc.at('config/server')
puts "host: #{server.attr('host')}"
puts "port: #{server.attr('port')}"

server.set_attr('host', 'prod.example.com')
server.append(CXLib::Element.new('timeout', items: [CXLib::ScalarNode.new('int', 30)]))

config = doc.root
cache = config.get('cache')
config.remove(cache)

puts "\n--- Modified document ---"
puts doc.to_cx

puts "\n=== Streaming ===\n\n"
CXLib.stream(CX_INPUT).each do |ev|
  if ev.start_element?
    attrs_str = ev.attrs.map { |a| "#{a.name}=#{a.value}" }.join('  ')
    puts "#{ev.name}  #{attrs_str}"
  end
end

SERVICES = <<~CX
  [services
    [service name=auth  port=8080 active=true]
    [service name=api   port=9000 active=false]
    [service name=web   port=80   active=true]
  ]
CX

puts "\n=== CX code (eval_code, v0.7.6) ===\n\n"
# Replaces the v0.7.0 sdoc.select/transform demo block — build a
# [?find PATTERN :yield expr] program (spec/code.md §5).
active_names = CXLib.eval_code(
  SERVICES,
  '[?find [service active=true] :yield $/@name]',
  'cx'
)
puts "active services: #{active_names}"

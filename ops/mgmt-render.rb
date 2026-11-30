#!/usr/bin/env ruby
# Render management Applications the way ops/check.rb and Argo do, then drop
# Secrets so a server-side dry-run never sends them to the API.
require 'yaml'
require 'open3'
require 'fileutils'
require_relative 'stages'

ROOT = File.expand_path('..', __dir__)
HELM = ENV.fetch('HELM', 'helm')
out_dir = ARGV.fetch(0) { abort 'usage: mgmt-render.rb DIR' }
FileUtils.mkdir_p(out_dir)

def documents(text)
  text.split(/^---\s*$/).reject { |s| s.strip.empty? }.map { |s| YAML.safe_load(s, permitted_classes: [Time], aliases: true) }.compact
end

def render(*args)
  output, error, status = Open3.capture3(*args)
  abort(error) unless status.success?
  documents(output)
end

stage_flags = Ceremony::PROMOTABLE.flat_map { |s| ['--set', "stages.#{s}=true"] }
profile = ['-f', "#{ROOT}/clusters/management/values.yaml", '-f', "#{ROOT}/clusters/management/cluster.yaml"]
apps = render(HELM, 'template', 'management', "#{ROOT}/charts/cluster-apps", *profile, *stage_flags)
apps.select! { |object| object.is_a?(Hash) && object['kind'] == 'Application' }

excluded = 0
skipped = []
rendered = []
apps.each do |app|
  name = app.dig('metadata', 'name')
  source = app.dig('spec', 'source')
  if source['directory']
    skipped << "#{name} directory source #{source['path']} is applied from its own repository, not this dry-run"
    next
  end
  chart = "#{ROOT}/#{source['path']}"
  values = source.dig('helm', 'valueFiles').flat_map { |file| ['-f', File.expand_path(file, chart)] }
  args = [HELM, 'template', source.dig('helm', 'releaseName'), chart,
          '--namespace', app.dig('spec', 'destination', 'namespace'),
          '--kube-version', '1.36.5', '--include-crds']
  args << '--skip-tests' if source.dig('helm', 'skipTests')
  objects = render(*args, *values)
  objects.each do |object|
    abort "#{name}: helm template emitted a non-object document" unless object.is_a?(Hash) && object['kind']
  end
  secrets, keep = objects.partition { |object| object['kind'] == 'Secret' }
  excluded += secrets.length
  File.write("#{out_dir}/#{name}.yaml", keep.map { |object| YAML.dump(object) }.join)
  rendered << [app.dig('metadata', 'annotations', 'argocd.argoproj.io/sync-wave').to_i, name]
end

order = rendered.sort_by { |wave, name| [wave, name] }.map(&:last)
File.write("#{out_dir}/order.txt", order.empty? ? '' : "#{order.join("\n")}\n")
File.write("#{out_dir}/skipped.txt", skipped.empty? ? '' : "#{skipped.join("\n")}\n")
File.write("#{out_dir}/stats.txt", "excluded_secrets=#{excluded}\n")
warn "mgmt-render: excluded #{excluded} Secret document(s)" unless excluded.zero?

# frozen_string_literal: true

# Copyright 2026 Teak.io, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require 'fileutils'
require 'open3'
require 'tmpdir'
require 'yaml'
require_relative '../lib/script_harness'

RSpec.describe 'bom_inject.sh' do
  SCRIPT = File.read(File.join(ScriptHarness::SCRIPTS_DIR, 'bom_inject.sh'))

  # Shaped like the service and base image templates.
  TEMPLATE = <<~'HCL'
    build {
      dynamic "source" {
        for_each = local.arch_map
        iterator = arch
        labels   = ["amazon-ebs.debian"]
        content {
          name = "debian_${arch.key}"
        }
      }

      provisioner "ansible" {
        playbook_file = "${path.root}/playbooks/server.yml"
      }

      # Clean up the server so we can pretend it's never been booted before.
      provisioner "shell" {
        inline = ["sudo userdel -rf admin"]
      }

      post-processor "manifest" {
        output = "${path.root}/manifests/packer-manifest.json"
      }
    }
  HCL

  around do |example|
    Dir.mktmpdir('bom-inject') do |dir|
      @dir = dir
      @work = File.join(dir, 'work')
      FileUtils.mkdir_p(File.join(dir, 'packer'))
      example.run
    end
  end

  def template(name = 'image.pkr.hcl')
    File.join(@dir, 'packer', name)
  end

  def inject(path: 'packer', env: {})
    env = { 'I_PATH' => path, 'BOM_WORK_DIR' => @work, 'BOM_COLLECTOR' => "#!/usr/bin/env bash\necho 'collect $HERE'" }.merge(env)
    Open3.capture3(env, 'bash', '-eo', 'pipefail', '-c', SCRIPT, chdir: @dir)
  end

  it 'adds the collector just above the cleanup, and leaves the rest alone' do
    File.write(template, TEMPLATE)
    _out, err, status = inject

    expect(status).to be_success, err
    result = File.read(template)
    before, after = TEMPLATE.split(/^(?=  # Clean up)/)
    expect(result).to start_with(before)
    expect(result).to end_with(after)

    added = result.delete_prefix(before).delete_suffix(after)
    expect(added.scan(/provisioner "(\w+)"/).flatten).to eq(%w[shell file shell])
    expect(added).to include(%(script          = "#{@work}/collect.sh"))
    expect(added).to include(%(destination = "#{@work}/images/${source.name}.tar.gz"))
    expect(added).to include("execute_command = \"sudo bash '{{ .Path }}'\"")
    expect(File.read(File.join(@work, 'collect.sh'))).to eq("#!/usr/bin/env bash\necho 'collect $HERE'\n")
  end

  it 'finds the one template with the cleanup among several, with I_PATH from the environment' do
    File.write(template('variables.pkr.hcl'), "variable \"region\" {}\n")
    File.write(template, TEMPLATE)
    _out, err, status = inject(path: '${TEMPLATE_DIR}', env: { 'TEMPLATE_DIR' => 'packer' })

    expect(status).to be_success, err
    expect(File.read(template)).to include('collect.sh')
    expect(File.read(template('variables.pkr.hcl'))).to eq("variable \"region\" {}\n")
  end

  it 'writes through a symlinked template' do
    File.write(File.join(@dir, 'base_image.pkr.hcl'), TEMPLATE)
    File.symlink(File.join(@dir, 'base_image.pkr.hcl'), template)
    _out, err, status = inject

    expect(status).to be_success, err
    expect(File.symlink?(template)).to be(true)
    expect(File.read(File.join(@dir, 'base_image.pkr.hcl'))).to include('collect.sh')
  end

  it "doesn't keep an earlier build's tarballs" do
    File.write(template, TEMPLATE)
    FileUtils.mkdir_p(File.join(@work, 'images'))
    File.write(File.join(@work, 'images', 'debian_old.tar.gz'), 'old')
    _out, err, status = inject

    expect(status).to be_success, err
    expect(Dir.glob(File.join(@work, 'images', '*'))).to be_empty
  end

  it 'skips a surrogate build, which has no cleanup comment to find' do
    surrogate = "source \"amazon-ebssurrogate\" \"debian\" {\n}\nbuild {}\n"
    File.write(template, surrogate)
    out, err, status = inject

    expect(status).to be_success, err
    expect(out).to include('no BOM')
    expect(File.read(template)).to eq(surrogate)
  end

  {
    'has no cleanup comment' => [TEMPLATE.sub(/^  # Clean up.*\n/, ''), /found 0/],
    'has two cleanup comments' => [TEMPLATE + "# Clean up the server so we can pretend again\n", /found 2/],
    'has no manifest post-processor' => [TEMPLATE.sub('post-processor "manifest"', 'post-processor "shell-local"'), /manifest post-processor/]
  }.each do |problem, (body, message)|
    it "fails the job when the template #{problem}" do
      File.write(template, body)
      _out, err, status = inject

      expect(status).not_to be_success
      expect(err).to match(message)
      expect(File.read(template)).to eq(body)
    end
  end

  it 'fails the job when there is no template' do
    _out, err, status = inject

    expect(status).not_to be_success
    expect(err).to include('no packer template')
  end

  it 'runs before the build in packer-build, which stores what it downloads' do
    command = YAML.safe_load_file(File.join(ScriptHarness::SCRIPTS_DIR, '..', 'commands', 'packer-build.yml'))
    runs = command['steps'].filter_map { |step| step['run'] if step.is_a?(Hash) }
    stored = command['steps'].filter_map { |step| step.dig('store_artifacts', 'path') if step.is_a?(Hash) }

    expect(runs.first['command']).to eq('<< include(scripts/bom_inject.sh) >>')
    expect(runs.first['environment']['BOM_COLLECTOR']).to eq('<< include(scripts/bom_collect.sh) >>')
    expect(runs.first['environment']).not_to have_key('BOM_WORK_DIR')
    expect(SCRIPT).to include('BOM_WORK_DIR="${BOM_WORK_DIR:-/tmp/teak-orb-bom}"')
    expect(stored).to include('/tmp/teak-orb-bom/images')
  end
end

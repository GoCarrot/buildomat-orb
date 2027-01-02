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

require_relative '../lib/script_harness'
require 'yaml'
require 'tmpdir'
require 'fileutils'
require 'open3'

RSpec.describe 'src/commands/packer-build.yml' do
  command = YAML.safe_load_file(File.expand_path('../src/commands/packer-build.yml', __dir__))
  build_env = command['steps'].filter_map { |s| s['run'] }.find { |r| r['name'] == 'Packer Build' }['environment']

  it 'retries lost ssh connections' do
    expect(build_env['ANSIBLE_SSH_RETRIES']).to eq('5')
  end

  it 'pins the python interpreter so discovery cannot fall back to /usr/bin/python' do
    expect(build_env['ANSIBLE_PYTHON_INTERPRETER']).to eq('/usr/bin/python3')
  end

  it 'publishes the BOMs after the build, with the vars it built with' do
    runs = command['steps'].filter_map { |s| s['run'] }
    publish = runs.find { |r| r['command'] == '<< include(scripts/bom_publish.sh) >>' }

    expect(runs.index(publish)).to be > runs.index { |r| r['name'] == 'Packer Build' }
    expect(publish['environment']).to eq('I_PATH' => '<< parameters.path >>', 'I_VAR' => '<< parameters.var >>',
                                         'I_ENFORCE_BOM' => '<< parameters.enforce_bom >>',
                                         'I_BOM_ROLE_PARAM_NAME' => '<< parameters.bom_role_param_name >>',
                                         'I_BOM_BUCKET_PARAM_NAME' => '<< parameters.bom_bucket_param_name >>')
    expect(publish['working_directory']).to eq('<< parameters.packer_working_directory >>')
  end

  it 'gets where to publish from the job, which defaults as the command does' do
    job = YAML.safe_load_file(File.expand_path('../src/jobs/packer-build.yml', __dir__))
    step = job['steps'].grep(Hash).filter_map { |s| s['packer-build'] }.first

    { 'bom_role_param_name' => 'packer', 'bom_bucket_param_name' => 'config/ServerImages/bom_bucket' }.each do |name, default|
      expect(command.dig('parameters', name, 'default')).to eq(default)
      expect(job.dig('parameters', name, 'default')).to eq(default)
      expect(step[name]).to eq("<< parameters.#{name} >>")
    end
  end

  it 'gets enforce_bom from the job' do
    job = YAML.safe_load_file(File.expand_path('../src/jobs/packer-build.yml', __dir__))
    step = job['steps'].grep(Hash).filter_map { |s| s['packer-build'] }.first

    expect(job.dig('parameters', 'enforce_bom', 'default')).to be(false)
    expect(command.dig('parameters', 'enforce_bom', 'default')).to be(false)
    expect(step['enforce_bom']).to eq('<< parameters.enforce_bom >>')
  end
end

RSpec.describe 'packer_build.sh (behavioral)' do
  let(:script) { File.read(File.join(ScriptHarness::SCRIPTS_DIR, 'packer_build.sh')) }

  around do |example|
    Dir.mktmpdir('packer-build-fixture') do |root|
      @root = root
      FileUtils.mkdir_p(File.join(root, 'packer'))
      stub = File.join(root, 'packer', 'packer')
      # One argv entry per line, so a split or merged arg is visible.
      # A call replays scenario/<n>.out and exits with scenario/<n>.rc when those exist.
      File.write(stub, <<~'BASH')
        #!/usr/bin/env bash
        dir="$(dirname "$0")"
        n=$(($(cat "$dir/calls" 2>/dev/null || echo 0) + 1))
        echo "$n" >"$dir/calls"
        echo "CALL:$n"
        for a in "$@"; do echo "ARG:$a"; done
        echo "PACKER_LOG:$PACKER_LOG"
        echo "BOM_BUILD:${BOM_BUILD_SERVICE-unset}|${BOM_BUILD_BRANCH-unset}|${BOM_BUILD_COMMIT-unset}"
        echo "ZONES:${PKR_VAR_availability_zone-unset}"
        [[ -f "$dir/scenario/$n.out" ]] && cat "$dir/scenario/$n.out"
        [[ -f "$dir/scenario/$n.sh" ]] && bash "$dir/scenario/$n.sh"
        if [[ -f "$dir/scenario/$n.rc" ]]; then exit "$(cat "$dir/scenario/$n.rc")"; fi
        exit "${FAKE_PACKER_EXIT:-0}"
      BASH
      FileUtils.chmod(0o755, stub)
      @out_path = File.join(root, 'out', 'nested')
      example.run
    end
  end

  def env(extra = {})
    { 'HOME' => @root, 'I_OUT_LOG' => 'build.log', 'I_OUT_PATH' => @out_path, 'I_PATH' => 'packer',
      'I_ONLY' => '', 'I_EXCEPT' => '', 'I_VAR' => '', 'I_PACKER_LOG' => '0' }.merge(extra)
  end

  # CircleCI runs a step's command as a string, so run it that way.
  def run_step(extra = {})
    Open3.capture3(env(extra), 'bash', '-eo', 'pipefail', '-c', script)
  end

  # Every call's args (ARG: lines), split on the CALL: marker the stub prints.
  def calls(stdout) = stdout.split(/^CALL:\d+$/).drop(1).map { |c| c.scan(/^ARG:(.*)$/).flatten }
  def zones(stdout) = stdout.scan(/^ZONES:(.*)$/).flatten

  def argv(stdout) = stdout.scan(/^ARG:(.*)$/).flatten

  # What call n prints and exits with.
  def script_call(n, out: '', rc: 1, finished: true)
    FileUtils.mkdir_p(File.join(@root, 'packer', 'scenario'))
    out += "==> Wait completed after 1 minute 2 seconds\n" if finished
    File.write(File.join(@root, 'packer', 'scenario', "#{n}.out"), out)
    File.write(File.join(@root, 'packer', 'scenario', "#{n}.rc"), rc.to_s)
  end

  # The line packer prints for a build that hit InsufficientInstanceCapacity, as in debian13_base job 1674.
  def ice(build, zone, listed)
    "2026-11-24T21:28:57Z: Build 'amazon-ebs.debian_#{build}' errored after 59 seconds 245 milliseconds: " \
      'Error launching source instance: InsufficientInstanceCapacity: We currently do not have sufficient ' \
      "m8g.xlarge capacity in the Availability Zone you requested (#{zone}). Our system will be working on " \
      'provisioning additional capacity. You can currently get m8g.xlarge capacity by not specifying an ' \
      "Availability Zone in your request or choosing #{listed.join(', ')}.\n"
  end

  def other_error(build)
    "2026-11-24T21:28:57Z: Build 'amazon-ebs.debian_#{build}' errored after 3 seconds 1 milliseconds: " \
      "Script exited with non-zero exit status: 1. Allowed exit codes are: [0]\n"
  end

  # What the publish step reads, as a build writes it.
  def left_behind(name) = File.join(@root, 'packer', 'manifests', name)

  def writes(n, name)
    FileUtils.mkdir_p(File.join(@root, 'packer', 'scenario'))
    File.write(File.join(@root, 'packer', 'scenario', "#{n}.sh"),
               "mkdir -p '#{File.dirname(left_behind(name))}' && : >'#{left_behind(name)}'\n")
  end

  { 'the template directory' => 'packer', 'a template file' => 'packer/image.pkr.hcl' }.each do |form, path|
    it "clears an earlier build's manifest and BOMs before building, given #{form}" do
      FileUtils.mkdir_p(left_behind('bom/old'))
      %w[packer-manifest.json bom/old/gems.txt debian_arm64.txt].each { |f| File.write(left_behind(f), 'old') }
      File.write(File.join(@root, 'packer', 'image.pkr.hcl'), '')
      writes(1, 'bom/arm64/gems.txt')
      _out, err, status = run_step('I_PATH' => File.join(@root, path))

      expect(status).to be_success, err
      expect(Dir.glob('**/*.*', base: left_behind('.')).sort).to eq(%w[bom/arm64/gems.txt debian_arm64.txt])
    end
  end

  it "keeps the first run's BOM through a zone rerun" do
    script_call(1, out: ice('arm64', 'us-east-1a', ['us-east-1b']))
    writes(1, 'bom/x86_64/gems.txt')
    writes(2, 'bom/arm64/gems.txt')
    _out, err, status = run_step('I_PATH' => File.join(@root, 'packer'))

    expect(status).to be_success, err
    expect(Dir.children(left_behind('bom')).sort).to eq(%w[arm64 x86_64])
  end

  it 'passes the base args and path when no only/except/var is set' do
    stdout, _, status = run_step
    expect(status).to be_success
    expect(argv(stdout)).to eq(['build', '-color=false', '-timestamp-ui', 'packer'])
  end

  it 'passes only, except and each comma separated var as its own arg' do
    stdout, _, status = run_step('I_ONLY' => 'amazon-ebs.base', 'I_EXCEPT' => 'vagrant.*',
                                 'I_VAR' => 'region=us-west-2,build_from_account=development-ci-cd')
    expect(status).to be_success
    expect(argv(stdout)).to eq(['build', '-color=false', '-timestamp-ui', '-only=amazon-ebs.base', '-except=vagrant.*',
                                '-var', 'region=us-west-2', '-var', 'build_from_account=development-ci-cd', 'packer'])
  end

  it 'splits var on commas and newlines, skips empty entries, and keeps spaces in a value' do
    stdout, _, status = run_step('I_VAR' => "a=1\nb=2,,x=a b\n")
    expect(status).to be_success
    expect(argv(stdout)).to eq(['build', '-color=false', '-timestamp-ui', '-var', 'a=1', '-var', 'b=2', '-var', 'x=a b', 'packer'])
  end

  it 'prints the final args to the log and hands PACKER_LOG to packer' do
    stdout, _, = run_step('I_EXCEPT' => 'vagrant.*', 'I_PACKER_LOG' => '1')
    expect(stdout).to include('packer build -color=false -timestamp-ui -except=vagrant.\\* packer')
    expect(stdout).to include('PACKER_LOG:1')
  end

  it "hands packer the build's service, branch and commit as BOM_BUILD_*, from CircleCI's variables" do
    stdout, _, = run_step('CIRCLE_PROJECT_REPONAME' => 'debian13_root', 'CIRCLE_BRANCH' => 'feat/x', 'CIRCLE_SHA1' => 'a' * 40)
    expect(stdout).to include("BOM_BUILD:debian13_root|feat/x|#{'a' * 40}")
  end

  it 'hands packer empty BOM_BUILD_* when CircleCI sets nothing, as on a laptop' do
    stdout, _, = run_step('CIRCLE_PROJECT_REPONAME' => nil, 'CIRCLE_BRANCH' => nil, 'CIRCLE_SHA1' => nil)
    expect(stdout).to include('BOM_BUILD:||')
  end

  it 'expands $NAME references in params' do
    stdout, _, = run_step('I_VAR' => 'branch=$BRANCH_X', 'BRANCH_X' => 'feat-1')
    expect(argv(stdout)).to include('branch=feat-1')
  end

  it 'tees output to $I_OUT_PATH/$I_OUT_LOG, creating the directory' do
    stdout, _, = run_step
    logged = File.read(File.join(@out_path, 'build.log'))
    expect(logged).to include('ARG:-timestamp-ui')
    expect(stdout).to include('ARG:-timestamp-ui')
  end

  it 'fails the step when packer fails' do
    _, _, status = run_step('FAKE_PACKER_EXIT' => '1')
    expect(status).not_to be_success
  end

  describe 'rerunning on InsufficientInstanceCapacity' do
    let(:zones_listed) { %w[us-east-1b us-east-1c us-east-1d us-east-1f] }

    it 'reruns only the failed build with the zones AWS lists, and succeeds' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed))
      stdout, _, status = run_step('I_ONLY' => 'amazon-ebs.*', 'I_EXCEPT' => 'vagrant.*', 'I_VAR' => 'region=us-east-1')

      expect(status).to be_success
      first, rerun = calls(stdout)
      expect(first).to eq(['build', '-color=false', '-timestamp-ui', '-only=amazon-ebs.*', '-except=vagrant.*',
                           '-var', 'region=us-east-1', 'packer'])
      expect(rerun).to eq(['build', '-color=false', '-timestamp-ui', '-only=amazon-ebs.debian_arm64',
                           '-except=vagrant.*', '-var', 'region=us-east-1', 'packer'])
      expect(zones(stdout)).to eq(['unset', 'us-east-1b,us-east-1c,us-east-1d,us-east-1f'])
    end

    it 'reruns every build that hit capacity' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed) + ice('x86_64', 'us-east-1a', zones_listed))
      stdout, = run_step
      expect(calls(stdout).last).to include('-only=amazon-ebs.debian_arm64,amazon-ebs.debian_x86_64')
    end

    it 'fails on the first try for a non-capacity error' do
      script_call(1, out: other_error('arm64'))
      stdout, _, status = run_step
      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(1)
    end

    it 'does not rerun when a capacity error comes with another failure' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed) + other_error('x86_64'))
      stdout, _, status = run_step
      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(1)
    end

    it 'does not rerun when a build failed to start, so a rerun could not make it' do
      script_call(1, out: "Error: 1 error(s) occurred:\n* communicator type is invalid\n" + ice('arm64', 'us-east-1a', zones_listed))
      stdout, _, status = run_step
      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(1)
    end

    it 'does not rerun when packer stopped before it finished waiting on the builds' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed), finished: false)
      stdout, _, status = run_step
      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(1)
    end

    it 'bounces between our two zones for all three reruns, then gives up showing the capacity error' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed))
      # Both of our zones are short, so AWS lists only zones we have no subnet in.
      script_call(2, out: ice('arm64', 'us-east-1b', %w[us-east-1c us-east-1d us-east-1f]))
      script_call(3, out: ice('arm64', 'us-east-1a', %w[us-east-1c us-east-1d us-east-1f]))
      script_call(4, out: ice('arm64', 'us-east-1b', %w[us-east-1c us-east-1d us-east-1f]))
      stdout, _, status = run_step

      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(4)
      # Each rerun may use every zone seen except the one that just failed.
      expect(zones(stdout)).to eq(['unset', 'us-east-1b,us-east-1c,us-east-1d,us-east-1f',
                                   'us-east-1a,us-east-1c,us-east-1d,us-east-1f',
                                   'us-east-1b,us-east-1c,us-east-1d,us-east-1f'])
      expect(stdout).to include('packer-build: giving up after 3 zone rerun(s)')
      expect(stdout.lines.last).to include('InsufficientInstanceCapacity')
    end

    it 'shows the capacity error when a rerun fails for another reason' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed))
      script_call(2, out: "Error: No Subnets was found matching filters\n" + other_error('arm64'))
      stdout, _, status = run_step

      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(2)
      expect(stdout.lines.last).to include('InsufficientInstanceCapacity')
    end

    it 'falls back to the other zones of the region when the error lists none' do
      line = ice('arm64', 'us-east-1c', []).sub(' or choosing .', '.')
      script_call(1, out: line)
      stdout, = run_step
      expect(zones(stdout).last).to eq('us-east-1a,us-east-1b,us-east-1d,us-east-1e,us-east-1f')
    end

    it 'gives up when no other zone is left' do
      script_call(1, out: ice('arm64', 'us-east-1a', []).sub(' or choosing .', '.').sub('(us-east-1a)', '(unknown)'))
      stdout, _, status = run_step
      expect(status).not_to be_success
      expect(calls(stdout).length).to eq(1)
      expect(stdout).to include('no other zone to try')
    end

    it 'keeps every attempt in the build log' do
      script_call(1, out: ice('arm64', 'us-east-1a', zones_listed))
      run_step
      expect(File.read(File.join(@out_path, 'build.log')).scan('CALL:').length).to eq(2)
    end
  end
end

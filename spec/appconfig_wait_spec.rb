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
require 'json'
require 'tmpdir'
require 'fileutils'
require 'open3'

RSpec.describe 'src/commands/terraform-apply.yml AppConfig wait' do
  command = YAML.safe_load_file(File.expand_path('../src/commands/terraform-apply.yml', __dir__))
  apply_steps = command['steps'].filter_map { |s| s['unless'] }.find { |u| u['condition'] == '<< parameters.dry_run >>' }['steps']
  names = apply_steps.filter_map { |s| s.is_a?(Hash) && s['run'] && s['run']['name'] }

  it 'waits after the apply, only when not a dry run' do
    expect(names).to eq(['Terraform Apply', 'Wait for AppConfig deployments'])
  end

  it 'reads the planfile and workspace the apply used' do
    env = apply_steps.filter_map { |s| s['run'] }.last['environment']
    expect(env).to include('I_PATH' => '<< parameters.path >>', 'I_PLAN_PATH' => '<< parameters.plan_path >>',
                           'I_PLAN' => '<< parameters.plan >>', 'I_WORKSPACE' => '<< parameters.workspace >>')
  end
end

RSpec.describe 'appconfig_wait.sh (behavioral)' do
  let(:script) { File.read(File.join(ScriptHarness::SCRIPTS_DIR, 'appconfig_wait.sh')) }
  let(:web) { 'aws_appconfig_deployment.carrot-web-deployment' }
  let(:secret) { 'module.config.aws_appconfig_deployment.secret["dataaccess"]' }

  around do |example|
    Dir.mktmpdir('appconfig-wait') do |root|
      @root = root
      FileUtils.mkdir_p([File.join(root, 'terraform'), File.join(root, 'bin'), File.join(root, 'states')])
      write_stub(File.join(root, 'terraform', 'terraform'), <<~BASH)
        case "$*" in
          *"show -json /plans/the.tfplan") cat "#{root}/plan.json" ;;
          *"show -json") cat "#{root}/state.json" ;;
          *) echo "unexpected terraform call: $*" >&2; exit 1 ;;
        esac
      BASH
      # get-deployment answers from states/<number>, one line per call, repeating
      # the last. A line of ERROR is a failed call.
      write_stub(File.join(root, 'bin', 'aws'), <<~BASH)
        echo "$AWS_ACCESS_KEY_ID $AWS_REGION $*" >> "#{root}/aws_calls"
        case "$*" in
          "ssm get-parameter --name /omat/account_registry/"*)
            case "${FAKE_REGISTRY:-}" in
              notfound) echo "An error occurred (ParameterNotFound)" >&2; exit 254 ;;
              denied) echo "An error occurred (AccessDeniedException)" >&2; exit 254 ;;
              *) echo '{"prefix":"/teak/workload-prod"}' ;;
            esac ;;
          "ssm get-parameter --name /teak/workload-prod/roles/admin "*) echo "arn:aws:iam::123456789012:role/admin" ;;
          "sts assume-role --role-arn arn:aws:iam::123456789012:role/admin "*)
            echo '{"Credentials":{"AccessKeyId":"ASSUMED","SecretAccessKey":"s3cr3t","SessionToken":"t0ken"}}' ;;
          "appconfig get-deployment "*)
            number=$(echo "$*" | sed 's/.*--deployment-number \\([0-9]*\\).*/\\1/')
            file="#{root}/states/$number"
            state=$(head -n 1 "$file")
            if [ "$(wc -l < "$file")" -gt 1 ]; then tail -n +2 "$file" > "$file.next"; mv "$file.next" "$file"; fi
            if [ "$state" = "ERROR" ]; then echo "An error occurred (ThrottlingException)" >&2; exit 254; fi
            echo "$state" ;;
          *) echo "unexpected aws call: $*" >&2; exit 1 ;;
        esac
      BASH
      example.run
    end
  end

  def write_stub(path, body)
    File.write(path, "#!/usr/bin/env bash\n#{body}")
    FileUtils.chmod(0o755, path)
  end

  def change(address, actions, type: 'aws_appconfig_deployment')
    { 'address' => address, 'mode' => 'managed', 'type' => type, 'change' => { 'actions' => actions } }
  end

  # Attribute names as provider v6.70.0 writes them.
  def resource(address, number)
    { 'address' => address, 'mode' => 'managed', 'type' => 'aws_appconfig_deployment',
      'values' => { 'application_id' => 'app1234', 'environment_id' => 'env5678', 'deployment_number' => number,
                    'arn' => "arn:aws:appconfig:us-west-2:123456789012:application/app1234/environment/env5678/deployment/#{number}" } }
  end

  def terraform(changes:, resources: [], child_resources: [])
    File.write(File.join(@root, 'plan.json'), JSON.generate('resource_changes' => changes))
    root_module = { 'resources' => resources, 'child_modules' => [{ 'address' => 'module.config', 'resources' => child_resources }] }
    File.write(File.join(@root, 'state.json'), JSON.generate('values' => { 'root_module' => root_module }))
  end

  def states(number, *values)
    File.write(File.join(@root, 'states', number.to_s), values.map { |v| "#{v}\n" }.join)
  end

  def one_deployment(*values)
    terraform(changes: [change(web, ['create'])], resources: [resource(web, 62)])
    states(62, *values)
  end

  def run_step(extra = {})
    env = { 'HOME' => @root, 'PATH' => "#{@root}/bin:#{ENV.fetch('PATH')}", 'AWS_ACCESS_KEY_ID' => 'CI', 'AWS_REGION' => 'eu-west-1',
            'I_PATH' => 'terraform', 'I_PLAN_PATH' => '/plans', 'I_PLAN' => 'the.tfplan', 'I_WORKSPACE' => 'workload-prod',
            'I_POLL_SECONDS' => '0', 'I_TIMEOUT_SECONDS' => '60' }.merge(extra)
    # CircleCI runs a step's command as a string, so run it that way.
    Open3.capture3(env, 'bash', '-eo', 'pipefail', '-c', script)
  end

  def aws_calls
    path = File.join(@root, 'aws_calls')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def polls = aws_calls.grep(/get-deployment/)

  it 'goes green on COMPLETE' do
    one_deployment('COMPLETE')
    stdout, stderr, status = run_step
    expect(status).to be_success, stderr
    expect(stdout).to include("#{web} (application app1234, environment env5678, deployment 62, us-west-2): COMPLETE")
  end

  %w[ROLLING_BACK ROLLED_BACK REVERTED].each do |state|
    it "goes red on #{state}, naming the deployment" do
      one_deployment(state)
      stdout, _, status = run_step
      expect(status).not_to be_success
      expect(stdout).to include("[FAIL] #{web} (application app1234, environment env5678, deployment 62, us-west-2): #{state}")
    end
  end

  it 'keeps polling through the bake, printing each answer' do
    one_deployment('DEPLOYING', 'BAKING', 'COMPLETE')
    stdout, stderr, status = run_step
    expect(status).to be_success, stderr
    expect(polls.size).to eq(3)
    expect(stdout.scan(/\[WAIT\].*: (\w+)$/).flatten).to eq(%w[DEPLOYING BAKING])
  end

  it 'waits for the others after one rolls back, then goes red' do
    terraform(changes: [change(web, ['create']), change(secret, %w[delete create])],
              resources: [resource(web, 62)], child_resources: [resource(secret, 7)])
    states(62, 'ROLLED_BACK')
    states(7, 'BAKING', 'COMPLETE')
    stdout, _, status = run_step
    expect(status).not_to be_success
    expect(stdout).to include("#{secret} (application app1234, environment env5678, deployment 7, us-west-2): COMPLETE")
    expect(polls.size).to eq(3)
  end

  it 'does nothing when the apply starts no deployment' do
    terraform(changes: [change(web, ['no-op']), change(secret, ['delete']), change(web, ['update']),
                        change('aws_s3_bucket.images', ['create'], type: 'aws_s3_bucket')],
              resources: [resource(web, 62)])
    stdout, stderr, status = run_step
    expect(status).to be_success, stderr
    expect(stdout).to include('No AppConfig deployments in this apply')
    expect(aws_calls).to be_empty
  end

  it 'fails when a planned deployment is not in state' do
    terraform(changes: [change(web, ['create'])])
    _, stderr, status = run_step
    expect(status).not_to be_success
    expect(stderr).to include("#{web} is in the plan but not in state")
  end

  it "polls as the workspace's admin role, in the deployment's region, without printing credentials" do
    one_deployment('COMPLETE')
    stdout, stderr, = run_step
    expect(polls).to all(start_with('ASSUMED ').and(include('--region us-west-2')))
    expect(aws_calls.first).to start_with('CI us-west-2 ssm get-parameter --name /omat/account_registry/workload-prod')
    expect(stdout + stderr).not_to include('s3cr3t')
    expect(stdout + stderr).not_to include('t0ken')
  end

  it 'uses the current credentials when the workspace has no registry entry' do
    one_deployment('COMPLETE')
    _, stderr, status = run_step('FAKE_REGISTRY' => 'notfound')
    expect(status).to be_success, stderr
    expect(polls).to all(start_with('CI '))
  end

  it 'uses the current credentials when there is no workspace' do
    one_deployment('COMPLETE')
    _, stderr, status = run_step('I_WORKSPACE' => '')
    expect(status).to be_success, stderr
    expect(aws_calls.size).to eq(1)
  end

  it 'fails on any other registry error' do
    one_deployment('COMPLETE')
    _, stderr, status = run_step('FAKE_REGISTRY' => 'denied')
    expect(status).not_to be_success
    expect(stderr).to include('AccessDeniedException')
    expect(polls).to be_empty
  end

  it 'fails when a deployment is still not settled at the timeout' do
    one_deployment('BAKING')
    stdout, _, status = run_step('I_TIMEOUT_SECONDS' => '0')
    expect(status).not_to be_success
    expect(stdout).to include("[FAIL] #{web} (application app1234, environment env5678, deployment 62, us-west-2): not settled after 0s")
  end

  it 'rides out two failed polls' do
    one_deployment('ERROR', 'ERROR', 'COMPLETE')
    _, stderr, status = run_step
    expect(status).to be_success, stderr
  end

  it 'gives up after three failed polls in a row' do
    one_deployment('ERROR', 'ERROR', 'ERROR', 'COMPLETE')
    stdout, _, status = run_step
    expect(status).not_to be_success
    expect(polls.size).to eq(3)
    expect(stdout).to include('[FAIL] get-deployment failed 3 times in a row')
  end
end

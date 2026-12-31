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
require 'tmpdir'
require 'yaml'

RSpec.describe 'generate_continue.sh param expansion (behavioral)' do
  around do |example|
    Dir.mktmpdir('generate-continue') do |dir|
      @dir = dir
      @out_path = File.join(dir, 'continue.yml')
      example.run
    end
  end

  def generate(overrides = {})
    env = {
      'I_AUTO_DEPLOY_NO_ROLLBACK_SERVICES' => '', 'I_AUTO_DEPLOY_SERVICES' => '',
      'I_APPROVE_DEPLOY_SERVICES' => '', 'I_PACKER_VERSION' => '1.12.0', 'I_PACKER_EXCEPT' => '',
      'I_PACKER_ONLY' => '', 'I_PACKER_LOG' => '', 'I_PACKER_PATH' => 'packer',
      'I_TERRAFORM_VERSION' => '1.10.5', 'I_PLATFORM' => 'linux_amd64',
      'I_PACKER_GITHUB_RELEASES_USER' => 'hashicorp', 'I_PACKER_GPG_KEY_ID' => 'ID',
      'I_PACKER_GPG_KEYSERVER' => 'keys.example', 'I_CONTEXTS' => '', 'I_OUT_PATH' => @out_path,
      'I_ORB' => 'teak/buildomat@0.1', 'I_ENFORCE_BOM' => 'false', 'I_BOM_ACCOUNT_CANONICAL_SLUG' => '',
      'I_BOM_ROLE_PARAM_NAME' => '', 'I_BOM_BUCKET_PARAM_NAME' => ''
    }.merge(overrides)
    ScriptHarness.source('generate_continue.sh', 'SetupEnv; GenerateContinue', env: env, chdir: @dir)
  end

  def references
    YAML.safe_load_file(@out_path, aliases: true, permitted_classes: [Symbol])['references']
  end

  it 'keeps every item of a newline separated service list' do
    result = generate('I_AUTO_DEPLOY_SERVICES' => "api\nworker", 'I_CONTEXTS' => "AWS-OIDC-Role\nSlack")

    expect(result.status).to be_success, result.stderr
    expect(result.stderr).not_to include('command not found')
    expect(references.dig('auto_deploy_rollback_services', 'parameters', 'service_name')).to eq(%w[api worker])
    expect(references.dig('CONTEXTS', 'context')).to eq(%w[AWS-OIDC-Role Slack])
  end

  it 'keeps every item of a comma separated service list' do
    expect(generate('I_APPROVE_DEPLOY_SERVICES' => 'api,worker').status).to be_success
    expect(references.dig('approve_deploy_services', 'parameters', 'service_name')).to eq(%w[api worker])
  end

  it 'expands environment references in params' do
    result = generate('I_TERRAFORM_VERSION' => '$TF_VER', 'I_APPROVE_DEPLOY_SERVICES' => "${SVC_A}\n$SVC_B",
                      'TF_VER' => '1.16.4', 'SVC_A' => 'api', 'SVC_B' => 'worker')

    expect(result.status).to be_success, result.stderr
    expect(references['TERRAFORM_VERSION']).to eq('1.16.4')
    expect(references.dig('approve_deploy_services', 'parameters', 'service_name')).to eq(%w[api worker])
  end

  it 'passes enforce_bom to packer builds only when it is on' do
    expect(generate.status).to be_success
    # Left out, a pipeline pinned to an orb without the parameter still validates.
    expect(references['packer-build']).not_to have_key('enforce_bom')

    %w[true 1].each do |on|
      expect(generate('I_ENFORCE_BOM' => on).status).to be_success
      expect(references.dig('packer-build', 'enforce_bom')).to be(true)
    end
  end

  it "gets enforce_bom from the command's parameter" do
    command = YAML.safe_load_file(File.expand_path('../src/commands/generate-continue.yml', __dir__))

    expect(command.dig('parameters', 'enforce_bom', 'default')).to be(false)
    expect(command['steps'].first.dig('run', 'environment', 'I_ENFORCE_BOM')).to eq('<< parameters.enforce_bom >>')
  end

  it 'passes where to publish BOMs to packer builds only when set' do
    expect(generate.status).to be_success
    expect(references['packer-build'].keys.grep(/\Abom_/)).to be_empty

    result = generate('I_BOM_ACCOUNT_CANONICAL_SLUG' => 'shared-services', 'I_BOM_ROLE_PARAM_NAME' => 'bom-writer',
                      'I_BOM_BUCKET_PARAM_NAME' => 'config/Boms/bucket')
    expect(result.status).to be_success, result.stderr
    expect(references['packer-build']).to include(
      'bom_account_canonical_slug' => 'shared-services', 'bom_role_param_name' => 'bom-writer',
      'bom_bucket_param_name' => 'config/Boms/bucket'
    )
  end

  it 'gets where to publish BOMs from the command, unset by default' do
    command = YAML.safe_load_file(File.expand_path('../src/commands/generate-continue.yml', __dir__))

    %w[bom_account_canonical_slug bom_role_param_name bom_bucket_param_name].each do |name|
      expect(command.dig('parameters', name, 'default')).to eq('')
      expect(command['steps'].first.dig('run', 'environment', "I_#{name.upcase}")).to eq("<< parameters.#{name} >>")
    end
  end

  it 'does not run shell syntax found in a param value' do
    marker = File.join(@dir, 'ran')
    result = generate('I_PACKER_PATH' => "packer; touch #{marker}", 'I_PLATFORM' => "$(touch #{marker}.sub)",
                      'I_PACKER_LOG' => "`touch #{marker}.tick`")

    expect(result.status).to be_success, result.stderr
    expect(Dir.children(@dir)).to contain_exactly('continue.yml')
  end
end

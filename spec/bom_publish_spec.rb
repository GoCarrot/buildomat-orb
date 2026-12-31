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
require 'json'
require 'open3'
require 'tmpdir'
require_relative '../lib/script_harness'

RSpec.describe 'bom_publish.sh' do
  PUBLISH = File.read(File.join(ScriptHarness::SCRIPTS_DIR, 'bom_publish.sh'))

  # What generate_continue.sh passes to every packer build.
  VAR = 'region=us-east-1,build_account_canonical_slug=production-ci-cd'

  around do |example|
    Dir.mktmpdir('bom-publish') do |dir|
      @dir = dir
      @repo = File.join(dir, 'repo')
      @uploads = File.join(dir, 'uploads')
      @log = File.join(dir, 'aws.log')
      @bom = File.join(@repo, 'packer/manifests/bom')
      FileUtils.mkdir_p([File.join(dir, 'bin'), @bom, @uploads])
      stub_aws
      example.run
    end
  end

  # Logs each call with the key it was made with, and keeps what gets uploaded.
  def stub_aws
    path = File.join(@dir, 'bin', 'aws')
    File.write(path, <<~'SH')
      #!/bin/sh
      echo "${AWS_ACCESS_KEY_ID} $*" >>"$AWS_LOG"
      case "$*" in
        *account_registry/production-ci-cd*) echo '{"prefix":"/teak/server/prod"}' ;;
        *account_registry/shared-services*) echo '{"prefix":"/teak/server/shared"}' ;;
        *"/prod/roles/packer "*|*"/shared/roles/packer "*) echo 'arn:aws:iam::1:role/packer' ;;
        *"/prod/roles/bom-writer "*) echo 'arn:aws:iam::1:role/bom-writer' ;;
        *"/prod/config/ServerImages/bom_bucket "*|*"/shared/config/ServerImages/bom_bucket "*) echo 'teak-image-bom' ;;
        *"/prod/config/Boms/bucket "*) echo 'other-bom' ;;
        "sts assume-role"*) echo '{"AccessKeyId":"PACKER","SecretAccessKey":"s","SessionToken":"t"}' ;;
        "s3 cp"*) [ -z "$UPLOAD_FAILS" ] || exit 1; to="$UPLOADS/${7#s3://*/}"; mkdir -p "$to" && cp -R "$6/." "$to" ;;
        "ec2 create-tags"*) ;;
        *) exit 1 ;;
      esac
    SH
    File.chmod(0o755, path)
  end

  # What an image build leaves for one arch. The orb knows nothing about the files.
  def bom(arch, files = { 'gems.txt' => "#{arch} gems\n" })
    files.each do |name, body|
      path = File.join(@bom, arch, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
  end

  def manifest(builds)
    File.write(File.join(@repo, 'packer/manifests/packer-manifest.json'), JSON.generate(
      'builds' => builds.map { |arch, ami| { 'name' => 'debian', 'artifact_id' => ami, 'custom_data' => { 'arch' => arch } } }
    ))
  end

  def built(*arches)
    arches.each { |arch| bom(arch) }
    manifest(arches.map { |arch| [arch, "us-east-1:ami-#{arch}"] })
  end

  def publish(env: {})
    env = {
      'I_PATH' => 'packer', 'I_VAR' => VAR, 'I_ENFORCE_BOM' => 'false', 'AWS_LOG' => @log, 'UPLOADS' => @uploads,
      # The parameters' defaults.
      'I_BOM_ACCOUNT_CANONICAL_SLUG' => '', 'I_BOM_ROLE_PARAM_NAME' => 'packer',
      'I_BOM_BUCKET_PARAM_NAME' => 'config/ServerImages/bom_bucket',
      'AWS_ACCESS_KEY_ID' => 'CIRCLE', 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH')}"
    }.merge(env)
    Open3.capture3(env, 'bash', '-eo', 'pipefail', '-c', PUBLISH, chdir: @repo)
  end

  def calls
    File.exist?(@log) ? File.readlines(@log, chomp: true) : []
  end

  def uploaded(path)
    File.read(File.join(@uploads, path))
  end

  def uploaded_files(ami)
    Dir.glob('**/*', File::FNM_DOTMATCH, base: File.join(@uploads, ami)).select { |f| File.file?(File.join(@uploads, ami, f)) }.sort
  end

  it "uploads each AMI's BOM as the packer role, then tags the AMI with where it is" do
    built('x86_64', 'arm64')
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded('ami-arm64/gems.txt')).to eq("arm64 gems\n")
    expect(uploaded('ami-x86_64/gems.txt')).to eq("x86_64 gems\n")
    expect(calls.grep(/ (s3|ec2) /)).to eq(%w[x86_64 arm64].flat_map do |arch|
      [
        "PACKER s3 cp --recursive --region us-east-1 packer/manifests/bom/#{arch} s3://teak-image-bom/ami-#{arch}/",
        "PACKER ec2 create-tags --region us-east-1 --resources ami-#{arch} --tags Key=ec2:SharedTag/Bom,Value=s3://teak-image-bom/ami-#{arch}/"
      ]
    end)
    expect(calls.grep(/ssm get-parameter/)).to all(start_with('CIRCLE '))
  end

  it 'uploads everything in the directory, as it is' do
    built('arm64')
    files = { 'repo/.yarnrc.yml' => "nodeLinker: node-modules\n", 'something/new' => "https://me@example.com\n" }
    bom('arm64', files)
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded_files('ami-arm64')).to eq(%w[gems.txt repo/.yarnrc.yml something/new])
    files.each { |name, body| expect(uploaded("ami-arm64/#{name}")).to eq(body) }
  end

  it 'fails, tagging nothing, when the upload fails' do
    built('arm64')
    _out, _err, status = publish(env: { 'UPLOAD_FAILS' => '1' })

    expect(status).not_to be_success
    expect(calls.grep(/ s3 cp/)).not_to be_empty
    expect(calls.grep(/create-tags/)).to be_empty
  end

  it 'tags each region an AMI was copied to' do
    bom('arm64')
    manifest([['arm64', 'us-east-1:ami-east,us-west-2:ami-west']])
    _out, err, status = publish

    expect(status).to be_success, err
    expect(calls.grep(/create-tags/).map { |c| c[/--region (\S+) --resources (\S+)/] }).to eq(
      ['--region us-east-1 --resources ami-east', '--region us-west-2 --resources ami-west']
    )
  end

  {
    'the build left no manifest' => [-> { bom('arm64') }, /no AMI to publish for/],
    'the manifest names no AMI' => [-> { bom('arm64'); manifest([]) }, /no AMI in/],
    'a BOM is for an arch no AMI has' => [
      -> { built('x86_64'); bom('amd64') }, %r{no AMI for manifests/bom/amd64}
    ]
  }.each do |problem, (setup, message)|
    it "fails the job when #{problem}" do
      instance_exec(&setup)
      _out, err, status = publish

      expect(status).not_to be_success
      expect(err).to match(message)
    end
  end

  it "fails the job when var doesn't name the account" do
    built('arm64')
    _out, err, status = publish(env: { 'I_VAR' => 'region=us-east-1' })

    expect(status).not_to be_success
    expect(err).to include('no build_account_canonical_slug')
  end

  context 'when configured to publish somewhere else' do
    before { built('arm64') }

    it "reads the named account's parameters, without var naming an account" do
      _out, err, status = publish(env: { 'I_BOM_ACCOUNT_CANONICAL_SLUG' => 'shared-services', 'I_VAR' => 'region=us-east-1' })

      expect(status).to be_success, err
      expect(calls.grep(/ssm get-parameter/).map { |c| c[/--name (\S+)/, 1] }).to eq(
        %w[/omat/account_registry/shared-services /teak/server/shared/roles/packer
           /teak/server/shared/config/ServerImages/bom_bucket]
      )
    end

    it 'assumes the named role' do
      _out, err, status = publish(env: { 'I_BOM_ROLE_PARAM_NAME' => 'bom-writer' })

      expect(status).to be_success, err
      expect(calls.grep(/sts assume-role/).first).to include('--role-arn arn:aws:iam::1:role/bom-writer ')
    end

    it 'uploads to the named bucket, and tags the AMI with it' do
      _out, err, status = publish(env: { 'I_BOM_BUCKET_PARAM_NAME' => 'config/Boms/bucket' })

      expect(status).to be_success, err
      expect(calls.grep(/ s3 cp/).first).to end_with(' s3://other-bom/ami-arm64/')
      expect(calls.grep(/create-tags/).first).to end_with('Value=s3://other-bom/ami-arm64/')
    end
  end

  # An image that doesn't collect one yet, and a surrogate build, which has no manifest either.
  it 'passes without calling AWS when the build left no BOM and enforce_bom is off' do
    out, err, status = publish

    expect(status).to be_success, err
    expect(out).to include('nothing to publish')
    expect(calls).to be_empty
  end

  # CircleCI may hand the shell a boolean as true or 1.
  %w[true 1].each do |on|
    it "fails the job when the build left no BOM and enforce_bom is #{on}" do
      _out, err, status = publish(env: { 'I_ENFORCE_BOM' => on })

      expect(status).not_to be_success
      expect(err).to include('the build left no BOM')
    end
  end

  # Copying an empty directory uploads nothing, so it mustn't get an AMI tagged.
  it 'counts an empty directory as no BOM' do
    manifest([%w[arm64 us-east-1:ami-arm64]])
    FileUtils.mkdir_p(File.join(@bom, 'arm64', 'repo'))
    _out, err, status = publish(env: { 'I_ENFORCE_BOM' => 'true' })

    expect(status).not_to be_success
    expect(err).to include('the build left no BOM')
    expect(calls).to be_empty
  end

  context 'when only one AMI has a BOM' do
    before do
      bom('arm64')
      manifest([%w[x86_64 us-east-1:ami-x86_64], %w[arm64 us-east-1:ami-arm64]])
    end

    it 'publishes that one and passes with enforce_bom off' do
      out, err, status = publish

      expect(status).to be_success, err
      expect(out).to include('no BOM for ami-x86_64 (x86_64)')
      expect(calls.grep(/create-tags/).map { |c| c[/--resources (\S+)/, 1] }).to eq(['ami-arm64'])
    end

    it "leaves an AMI untagged when its directory is empty" do
      FileUtils.mkdir_p(File.join(@bom, 'x86_64', 'repo'))
      out, err, status = publish

      expect(status).to be_success, err
      expect(out).to include('no BOM for ami-x86_64 (x86_64)')
      expect(calls.grep(/create-tags/).map { |c| c[/--resources (\S+)/, 1] }).to eq(['ami-arm64'])
    end

    it 'publishes that one, then fails, with enforce_bom on' do
      _out, err, status = publish(env: { 'I_ENFORCE_BOM' => 'true' })

      expect(status).not_to be_success
      expect(err).to include('these have no BOM: ami-x86_64')
      expect(calls.grep(/create-tags/).map { |c| c[/--resources (\S+)/, 1] }).to eq(['ami-arm64'])
    end
  end
end

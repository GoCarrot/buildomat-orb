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
      @work = File.join(dir, 'work')
      @uploads = File.join(dir, 'uploads')
      @log = File.join(dir, 'aws.log')
      @bom = File.join(@repo, 'packer/manifests/bom')
      FileUtils.mkdir_p([File.join(dir, 'bin'), @bom, @uploads])
      Open3.capture2('git', 'init', '-q', @repo)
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
        *"/teak/server/prod/roles/packer"*) echo 'arn:aws:iam::1:role/packer' ;;
        *"/teak/server/prod/config/ServerImages/bom_bucket"*) echo 'teak-image-bom' ;;
        "sts assume-role"*) echo '{"AccessKeyId":"PACKER","SecretAccessKey":"s","SessionToken":"t"}' ;;
        "s3 cp"*) [ -z "$UPLOAD_FAILS" ] || exit 1; cp -R "$6" "$UPLOADS/" ;;
        "ec2 create-tags"*) ;;
        *) exit 1 ;;
      esac
    SH
    File.chmod(0o755, path)
  end

  def repo_file(name, body)
    path = File.join(@repo, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end

  def tarball(arch)
    Dir.mktmpdir do |image|
      File.write(File.join(image, 'gems.txt'), "#{arch} gems\n")
      system('tar', '-C', image, '-czf', File.join(@bom, "debian_#{arch}.tar.gz"), '.', exception: true)
    end
  end

  def manifest(builds)
    File.write(File.join(@repo, 'packer/manifests/packer-manifest.json'), JSON.generate(
      'builds' => builds.map { |arch, ami| { 'name' => 'debian', 'artifact_id' => ami, 'custom_data' => { 'arch' => arch } } }
    ))
  end

  def built(*arches)
    arches.each { |arch| tarball(arch) }
    manifest(arches.map { |arch| [arch, "us-east-1:ami-#{arch}"] })
  end

  def publish(env: {}, chdir: @repo)
    env = {
      'I_PATH' => 'packer', 'I_VAR' => VAR, 'I_ENFORCE_BOM' => 'false', 'BOM_WORK_DIR' => @work, 'AWS_LOG' => @log, 'UPLOADS' => @uploads,
      'AWS_ACCESS_KEY_ID' => 'CIRCLE', 'PATH' => "#{@dir}/bin:#{ENV.fetch('PATH')}"
    }.merge(env)
    Open3.capture3(env, 'bash', '-eo', 'pipefail', '-c', PUBLISH, chdir: chdir)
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
        "PACKER s3 cp --recursive --region us-east-1 #{@work}/publish/ami-#{arch} s3://teak-image-bom/ami-#{arch}/",
        "PACKER ec2 create-tags --region us-east-1 --resources ami-#{arch} --tags Key=ec2:SharedTag/Bom,Value=s3://teak-image-bom/ami-#{arch}/"
      ]
    end)
    expect(calls.grep(/ssm get-parameter/)).to all(start_with('CIRCLE '))
  end

  it "uploads the checkout root's lockfiles and audit ignores, and none deeper" do
    built('arm64')
    repo_file('Gemfile.lock', "GEM\n  remote: https://rubygems.org/\n")
    repo_file('yarn.lock', "resolved \"https://registry.yarnpkg.com/@babel/core.tgz\"\n")
    repo_file('package.json', '{"scripts":{"lint:audit":"yarn npm audit --exclude angular"}}')
    repo_file('.bundler-audit.yml', "ignore: [CVE-1]\n")
    repo_file('script/client/Gemfile.lock', 'tooling')
    repo_file('vendor/thing/package-lock.json', 'vendored')
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded_files('ami-arm64')).to eq(%w[gems.txt repo/.bundler-audit.yml repo/Gemfile.lock repo/package.json repo/yarn.lock])
    expect(uploaded('ami-arm64/repo/yarn.lock')).to include('https://registry.yarnpkg.com/@babel/core.tgz')
  end

  it "finds the checkout root's lockfiles from a packer working directory below it" do
    built('arm64')
    repo_file('Gemfile.lock', 'root')
    _out, err, status = publish(env: { 'I_PATH' => '.' }, chdir: File.join(@repo, 'packer'))

    expect(status).to be_success, err
    expect(uploaded('ami-arm64/repo/Gemfile.lock')).to eq('root')
  end

  it 'leaves package.json out without a JavaScript lockfile' do
    built('arm64')
    repo_file('package.json', '{}')
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded_files('ami-arm64')).to eq(%w[gems.txt])
  end

  it 'publishes a JavaScript lockfile that has no package.json beside it' do
    built('arm64')
    repo_file('yarn.lock', "lock\n")
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded_files('ami-arm64')).to eq(%w[gems.txt repo/yarn.lock])
  end

  it 'takes package server credentials out of what it uploads' do
    built('arm64')
    repo_file('Gemfile.lock', "GEM\n  remote: https://s3cret-token@repo.fury.io/alexsc/\n  specs:\n")
    repo_file('.yarnrc.yml', <<~YML)
      npmScopes:
        gocarrot:
          npmAuthToken: s3cret-token
          npmAuthIdent: "me:s3cret-token"
          npmRegistryServer: "https://user:s3cret-token@npm.fury.io/alexsc/"
    YML
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded('ami-arm64/repo/Gemfile.lock')).to eq("GEM\n  remote: https://repo.fury.io/alexsc/\n  specs:\n")
    expect(uploaded('ami-arm64/repo/.yarnrc.yml')).to eq(
      "npmScopes:\n  gocarrot:\n    npmRegistryServer: \"https://npm.fury.io/alexsc/\"\n"
    )
    expect(File.read(File.join(@repo, 'Gemfile.lock'))).to include('s3cret-token')
  end

  it 'fails, uploading nothing, when a credential is still there after stripping' do
    built('arm64')
    repo_file('Gemfile.lock', "  remote: https://me@example.com:s3cret@repo.fury.io/alexsc/\n")
    _out, err, status = publish

    expect(status).not_to be_success
    expect(err).to include('a credential survived in Gemfile.lock')
    expect(calls.grep(/ s3 /)).to be_empty
  end

  {
    'a block scalar' => "npmAuthToken: >-\n  s3cret-token\n",
    'a key with nothing after it' => "npmAuthIdent:\n  me:s3cret-token\n"
  }.each do |form, yarnrc|
    it "fails, uploading nothing, when a yarn credential is below its key, as #{form}" do
      built('arm64')
      repo_file('.yarnrc.yml', yarnrc)
      _out, err, status = publish

      expect(status).not_to be_success
      expect(err).to include("a credential in .yarnrc.yml isn't on its key's line")
      expect(calls.grep(/ s3 /)).to be_empty
    end
  end

  it 'fails, tagging nothing, when the upload fails' do
    built('arm64')
    _out, _err, status = publish(env: { 'UPLOAD_FAILS' => '1' })

    expect(status).not_to be_success
    expect(calls.grep(/ s3 cp/)).not_to be_empty
    expect(calls.grep(/create-tags/)).to be_empty
  end

  it 'tags each region an AMI was copied to' do
    tarball('arm64')
    manifest([['arm64', 'us-east-1:ami-east,us-west-2:ami-west']])
    _out, err, status = publish

    expect(status).to be_success, err
    expect(calls.grep(/create-tags/).map { |c| c[/--region (\S+) --resources (\S+)/] }).to eq(
      ['--region us-east-1 --resources ami-east', '--region us-west-2 --resources ami-west']
    )
  end

  it "uploads nothing an earlier publish staged" do
    built('arm64')
    FileUtils.mkdir_p(File.join(@work, 'repo'))
    File.write(File.join(@work, 'repo', 'yarn.lock'), 'stale')
    _out, err, status = publish

    expect(status).to be_success, err
    expect(uploaded_files('ami-arm64')).to eq(%w[gems.txt])
  end

  {
    'the build left no manifest' => [-> { tarball('arm64') }, /no AMI to publish for/],
    'the manifest names no AMI' => [-> { tarball('arm64') && manifest([]) }, /no AMI in/],
    'a BOM is for an arch no AMI has' => [
      -> { built('x86_64') && tarball('amd64') }, /no AMI for debian_amd64\.tar\.gz/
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

  context 'when only one AMI has a BOM' do
    before do
      tarball('arm64')
      manifest([%w[x86_64 us-east-1:ami-x86_64], %w[arm64 us-east-1:ami-arm64]])
    end

    it 'publishes that one and passes with enforce_bom off' do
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

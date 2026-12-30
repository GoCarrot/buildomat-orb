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
require_relative '../lib/script_harness'

RSpec.describe 'bom_collect.sh' do
  COLLECT = File.join(ScriptHarness::SCRIPTS_DIR, 'bom_collect.sh')

  around do |example|
    Dir.mktmpdir('bom-collect') do |dir|
      @root = File.join(dir, 'image')
      @bin = File.join(dir, 'bin')
      @out = File.join(dir, 'teak-bom')
      FileUtils.mkdir_p([@root, @bin])

      stub('dpkg-query', <<~'SH')
        if [ "$2" = "-f" ]; then printf 'openssl\t3.5.0\nopenssl\t3.5.0\n'; else printf 'libssl3\t3.5.0\nopenssl\t3.5.0\n'; fi
      SH
      stub('bundle', 'echo "  * from-$(basename "$PWD") (1.0.0)"')
      example.run
    end
  end

  def stub(name, body, dir: @bin)
    path = File.join(dir, name)
    FileUtils.mkdir_p(dir)
    File.write(path, "#!/bin/sh\n#{body}")
    File.chmod(0o755, path)
  end

  def image_file(path, body = '')
    full = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, body)
  end

  # The homes debian13_base and a service image end up with.
  def gems
    image_file('opt/fluent/specifications/fluentd-1.19.4.gemspec')
    image_file('opt/teak-configurator/specifications/config_o_mat-0.5.11.gemspec')
    image_file('usr/lib/ruby/gems/3.3.0/specifications/default/json-2.6.3.gemspec')
    image_file('srv/app/vendor/bundle/ruby/3.3.0/specifications/rails-8.0.1.gemspec')
  end

  # A second Ruby, with its own version of a default gem.
  def second_ruby
    image_file('usr/local/lib/ruby/gems/4.0.0/specifications/default/json-2.18.3.gemspec')
  end

  def collect
    env = { 'BOM_ROOT' => @root, 'BOM_OUT' => @out, 'PATH' => "#{@bin}:#{ENV.fetch('PATH')}" }
    Open3.capture3(env, 'bash', COLLECT)
  end

  def bom(file)
    File.read(File.join(@out, file))
  end

  it 'lists every gem home on the image, not the fixtures a gem ships' do
    gems
    second_ruby
    image_file('opt/fluent/gems/fluentd-1.19.4/test/fixture/specifications/fake-9.9.9.gemspec')
    image_file('srv/app/vendor/bundle/ruby/3.3.0/bundler/gems/git-abc123/spec/specifications/fake-9.9.9.gemspec')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems.txt')).to eq(<<~TXT)
      # /opt/fluent
      fluentd-1.19.4
      # /opt/teak-configurator
      config_o_mat-0.5.11
      # /srv/app/vendor/bundle/ruby/3.3.0
      rails-8.0.1
      # /usr/lib/ruby/gems/3.3.0
      default/json-2.6.3
      # /usr/local/lib/ruby/gems/4.0.0
      default/json-2.18.3
    TXT
  end

  it "asks each app's bundle, and no lockfile deeper than the app's own" do
    gems
    image_file('srv/app/Gemfile.lock')
    image_file('srv/teakflake/Gemfile.lock')
    image_file('srv/app/script/client/Gemfile.lock')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('bundle.txt')).to eq(<<~TXT)
      # /srv/app
        * from-app (1.0.0)
      # /srv/teakflake
        * from-teakflake (1.0.0)
    TXT
  end

  it 'records Ruby, nvm Node and Debian packages, and tars it all' do
    gems
    stub('ruby', 'printf 3.3.14', dir: File.join(@root, 'usr/local/bin'))
    image_file('root/.nvm/versions/node/v22.17.1/bin/node')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('ruby_versions.txt')).to eq("/usr/local/bin/ruby 3.3.14\n")
    expect(bom('node_versions.txt')).to eq("/root/.nvm/versions/node/v22.17.1/bin/node 22.17.1\n")
    expect(bom('debian_packages.txt')).to eq("libssl3\t3.5.0\nopenssl\t3.5.0\n")
    expect(bom('debian_source_packages.txt')).to eq("openssl\t3.5.0\n")

    listed, = Open3.capture2('tar', '-tzf', "#{@out}.tar.gz")
    expect(listed.split.map { |name| name.delete_prefix('./') }.reject(&:empty?)).to contain_exactly(
      'bundle.txt', 'debian_packages.txt', 'debian_source_packages.txt', 'gems.txt', 'node_versions.txt', 'ruby_versions.txt'
    )
  end

  it 'keeps going when a directory vanishes under the scan' do
    gems
    image_file('root/.nvm/versions/node/v22.17.1/bin/node')
    # find walks on past a path that disappears, then exits 1.
    stub('find', '/usr/bin/find "$@"; echo "find: gone: No such file or directory" >&2; exit 1')
    _out, err, status = collect

    expect(status).to be_success, err
    expect(bom('gems.txt')).to include('fluentd-1.19.4')
    expect(bom('node_versions.txt')).to include('22.17.1')
  end

  it 'fails the build when it finds no gems' do
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to include('no gems listed')
  end

  it 'fails the build when it finds no Debian packages' do
    gems
    stub('dpkg-query', 'exit 0')
    _out, err, status = collect

    expect(status).not_to be_success
    expect(err).to include('no Debian packages')
  end

  it "fails the build when an app's bundle can't be listed" do
    gems
    image_file('srv/app/Gemfile.lock')
    stub('bundle', 'exit 1')
    _out, _err, status = collect

    expect(status).not_to be_success
  end

  it "finds Debian's bundler when there is only the versioned name, as on thezoo" do
    stub('bundle3.3', '')
    FileUtils.rm(File.join(@bin, 'bundle'))
    %w[grep head].each do |tool|
      path, = Open3.capture2('sh', '-c', "command -v #{tool}")
      File.symlink(path.strip, File.join(@bin, tool))
    end

    result = ScriptHarness.source('bom_collect.sh', "PATH=#{@bin}\nBundleCommand")

    expect(result.stdout.strip).to eq('bundle3.3'), result.stderr
  end
end

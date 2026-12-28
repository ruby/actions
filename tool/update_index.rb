#!/usr/bin/env ruby
# frozen_string_literal: true

# Regenerates the indexes of https://cache.ruby-lang.org/pub/ruby/ from
# the objects in the bucket.
#
#   ruby tool/update_index.rb [--upload] [index.txt] [index.json]
#
# Without a name it regenerates both.  Without --upload it only shows
# the diff against the published index.

require "bundler/inline"

gemfile do
  source "https://rubygems.org"
  gem "aws-sdk-s3"
  # aws-sdk-core probes for an XML library at runtime instead of
  # depending on one, and bundler hides the bundled rexml gem unless it
  # is listed here.
  gem "rexml"
end

require 'aws-sdk-s3'
require 'digest'
require 'json'
require 'open-uri'
require 'pathname'

BUCKET = 'ftp.r-l.o'
INDEX_KEYS = {
  'index.txt' => 'pub/ruby/index.txt',
  'index.json' => 'pub/ruby/binaries/index.json',
}.freeze

PKG_EXTS = %w(.tar.gz .tar.bz2 .tar.xz .zip).freeze
EXT_NAMES = %w(.gz .bz2 .zip .xz).freeze
DIRS = %w(
  1.0 1.1a 1.1b 1.1c 1.1d 1.2 1.3 1.4 1.6 1.8 1.9
  2.0 2.1 2.2 2.3 2.4 2.5 2.6 2.7
  3.0 3.1 3.2 3.3 3.4 3.5
  4.0 4.1 4.2
).freeze

def load_existing_index(bucket)
  res = bucket.object("pub/ruby/index.txt").get
  entries = {}
  res.body.read.each_line do |line|
    line = line.chomp
    columns = line.split("\t")
    next unless columns.length == 5
    entries[columns[1]] = line
  end
  [entries, res.last_modified]
rescue Aws::S3::Errors::NoSuchKey
  [{}, nil]
end

def create_index(bucket)
  existing_entries, index_mtime = load_existing_index(bucket)
  cache_dir = Pathname(ENV['XDG_CACHE_HOME'] || "#{ENV['HOME']}/.cache") + 'snapshot'
  cache_dir.mkpath
  File.open('index.txt', 'w') do |f|
    f.puts "name\turl\tsha1\tsha256\tsha512"
    DIRS.each do |dir|
      bucket.objects({prefix: "pub/ruby/#{dir}"}).each do |pkg|
        path = Pathname(pkg.key)
        next unless EXT_NAMES.include?(path.extname)
        basename = path.basename.to_s
        name = basename.sub(/#{Regexp.union(PKG_EXTS)}\z/o, '')
        next unless name.start_with?('ruby-')
        uri = URI("https://cache.ruby-lang.org/#{pkg.key}")
        if index_mtime && pkg.last_modified < index_mtime && (line = existing_entries[uri.to_s])
          f.puts line
          next
        end
        STDERR.puts "Processing #{path}"
        cache = cache_dir + basename
        if cache.exist?
          STDERR.puts 'Read from cache'
          body = cache.read
        else
          retry_count = 5
          begin
            # This access is flaky, so we need to retry
            body = uri.read
          rescue Net::ReadTimeout => e
            if retry_count.zero?
              STDERR.puts 'Failed to download'
              raise e
            else
              retry_count -= 1
              sleep 5
              retry
            end
          end
          cache.write(body)
        end
        digests = %w(SHA1 SHA256 SHA512).map do |algm|
          Digest(algm).hexdigest(body)
        end.join("\t")
        f.puts "#{name}\t#{uri}\t#{digests}"
      end
    end
  end
end

# index.json lists the objects under pub/ruby/binaries/mswin64/.  It
# follows the shape of PEP 773 (pymanager) feeds: a flat list of builds,
# newest first, each carrying resolution tags.  The file is always
# generated from scratch; S3 is the single source of truth, so a lost or
# corrupt index heals on the next run.
#
# x64 and arm64 packages share the directory and the index.  Tags are
# assigned within each platform, so a consumer filters by "platform"
# before resolving a tag.
#
# Tag vocabulary (follows ruby-build naming):
#   release 4.0.5        -> ["4.0.5", "4.0", "4"]
#   prerelease 4.1.0-rc1 -> ["4.1.0-rc1"]  (exact match only)
#   dev build            -> ["4.1-dev", "4.1-dev-20260712",
#                            "4.1.0dev-20260712-0123456789"]
#                           plus "ruby-dev" on the newest dev series
#
# A reissued package (ruby-4.0.5-1-x64-mswin64_140.zip) supersedes the
# previous revision: only the highest revision of a version carries the
# resolution tags, while older revisions stay listed (the bucket is
# append-only) but resolve solely by their revisioned exact name.  The
# first publication of a version is revision 0, so it keeps a name to
# resolve by once a reissue takes the plain tags away from it.
#
# Every entry carries the same keys, using null where a key does not
# apply, so consumers never have to test for a key's presence:
#
#   name          zip root directory, which is also the basename
#   version       upstream version string.  Its syntax depends on the
#                 channel ("4.0.5", "4.1.0-rc1", "4.1.0dev"), so resolve
#                 through "tags" rather than parsing it
#   channel       release | prerelease | dev
#   revision      reissue number for release and prerelease, null for dev
#   tags          resolution tags, see above
#   platform, url, sha256, size
#   commit        abbreviated commit for dev, null otherwise
#   commit_date   date that commit was authored, null outside dev
#   published_at  date the object was uploaded to the bucket
#   signed        whether the PE files carry an Authenticode signature
#
# Checksums are read from the .zip.sha256 files uploaded next to each
# zip; the zips themselves are never downloaded.  The "signed" flag is
# read from the S3 object metadata (signed=true) stamped by the
# uploading workflow.

PREFIX = 'pub/ruby/binaries/mswin64/'
PLATFORM = /(?:x64|arm64)-mswin64_140/

Build = Struct.new(
  :name, :version, :channel, :revision, :tags, :platform, :url, :sha256,
  :size, :commit, :commit_date, :published_at, :signed, keyword_init: true
)

def sha256_for(bucket, key)
  body = bucket.object("#{key}.sha256").get.body.read
  sha = body.split.first
  raise "malformed checksum file for #{key}: #{body.inspect}" unless sha&.match?(/\A[0-9a-f]{64}\z/)
  sha
rescue Aws::S3::Errors::NoSuchKey
  raise "missing checksum file #{key}.sha256"
end

def signed?(bucket, key)
  bucket.object(key).metadata['signed'] == 'true'
end

def scan_builds(bucket)
  builds = []
  bucket.objects(prefix: PREFIX).each do |obj|
    next unless obj.key.end_with?('.zip')
    # A repacked copy of the newest dev build under a stable URL, see mswin-snapshot.yml
    next if obj.key.match?(%r{\A#{PREFIX}dev/ruby-head-#{PLATFORM}\.zip\z}o)
    basename = File.basename(obj.key)
    common = {
      name: basename.delete_suffix('.zip'),
      url: "https://cache.ruby-lang.org/#{obj.key}",
      sha256: sha256_for(bucket, obj.key),
      size: obj.size,
      published_at: obj.last_modified.utc.strftime('%Y-%m-%d'),
      signed: signed?(bucket, obj.key),
    }
    if obj.key.start_with?("#{PREFIX}dev/")
      m = basename.match(/\Aruby-(?<ver>\d+\.\d+\.\d+dev)-(?<date>\d{8})-(?<commit>\h{10})-(?<platform>#{PLATFORM})\.zip\z/o)
      raise "unrecognized dev package name: #{basename}" unless m
      series = m[:ver][/\A\d+\.\d+/]
      builds << Build.new(
        version: m[:ver],
        platform: m[:platform],
        channel: 'dev',
        revision: nil,
        tags: [
          "#{series}-dev",
          "#{series}-dev-#{m[:date]}",
          "#{m[:ver]}-#{m[:date]}-#{m[:commit]}",
        ],
        commit: m[:commit],
        commit_date: m[:date].gsub(/\A(\d{4})(\d{2})(\d{2})\z/, '\1-\2-\3'),
        **common,
      )
    else
      # A trailing -<digits> is a reissue revision; a trailing -rc1 or
      # -preview1 is a prerelease.
      m = basename.match(/\Aruby-(?<ver>\d+\.\d+\.\d+(?:-[a-z]\w*)?)(?:-(?<rev>\d+))?-(?<platform>#{PLATFORM})\.zip\z/o)
      raise "unrecognized release package name: #{basename}" unless m
      builds << Build.new(
        version: m[:ver],
        platform: m[:platform],
        channel: m[:ver].include?('-') ? 'prerelease' : 'release',
        revision: m[:rev]&.to_i || 0,
        tags: [], # assigned by tag_releases once all revisions are known
        commit: nil,
        commit_date: nil,
        **common,
      )
    end
  end
  builds
end

def tag_releases(builds)
  builds.reject { |b| b.channel == 'dev' }.group_by { |b| [b.platform, b.version] }.each_value do |revisions|
    winner = revisions.max_by(&:revision)
    revisions.each do |b|
      # A superseded revision keeps only its revisioned exact name, so
      # it stays reachable after the plain tags move to the reissue.
      b.tags << "#{b.version}-#{b.revision}" if revisions.size > 1
      next unless b.equal?(winner)
      b.tags << b.version
      unless b.channel == 'prerelease' # preview/rc resolve by exact match only
        series = b.version[/\A\d+\.\d+/]
        b.tags << series << series[/\A\d+/]
      end
    end
  end
end

def tag_ruby_dev(builds)
  builds.select { |b| b.channel == 'dev' }.group_by(&:platform).each_value do |devs|
    newest = devs.map { |b| b.version[/\A\d+\.\d+/] }.max_by { |s| Gem::Version.new(s) }
    devs.each do |b|
      b.tags << 'ruby-dev' if b.version.start_with?("#{newest}.")
    end
  end
end

CHANNEL_RANK = { 'release' => 2, 'dev' => 1, 'prerelease' => 0 }.freeze

def sort_builds(builds)
  # Version-first, so a backfilled old release cannot shadow a newer one
  # for consumers that pick the first entry.  Within one version the
  # channel rank decides: Gem::Version would order the string segments
  # of "4.1.0.dev" and "4.1.0.preview1" alphabetically and sink today's
  # snapshot below a months-old preview.  The commit breaks ties between
  # two dev builds of the same day, and the platform between the x64 and
  # arm64 packages of one build, so the order stays total.
  builds.sort_by do |b|
    [
      Gem::Version.new(b.version.sub(/dev\z/, '').sub(/-.*\z/, '')),
      CHANNEL_RANK.fetch(b.channel),
      b.revision || 0, # dev builds carry no revision
      b.commit_date || b.published_at,
      b.commit || '',
      b.platform,
    ]
  end.reverse
end

def create_binaries_index(bucket)
  builds = scan_builds(bucket)
  tag_releases(builds)
  tag_ruby_dev(builds)
  # to_h, not to_h.compact: every entry carries every key, so a consumer
  # never has to distinguish "absent" from "not applicable".
  index = {
    schema: 1,
    next: nil,
    builds: sort_builds(builds).map(&:to_h),
  }
  File.write('index.json', JSON.pretty_generate(index) + "\n")
end

def diff_index(name)
  STDERR.puts "=== #{name} diff (published -> generated) ==="
  unless system(*%W(curl -fsS -o #{name}~ https://cache.ruby-lang.org/#{INDEX_KEYS[name]}))
    STDERR.puts 'no published index to compare against'
    return
  end
  # git diff exits 1 when there is a difference, which is the normal
  # case, so its status says nothing useful here.
  system(*%W(git diff --no-index #{name}~ #{name}))
end

def upload_index(bucket, name)
  STDERR.puts "Upload #{INDEX_KEYS[name]}"
  options = name.end_with?('.json') ? {content_type: 'application/json'} : {}
  bucket.object(INDEX_KEYS[name]).upload_file(name, **options)
end

def purge_fastly(name)
  system(*%W(curl -sS -X PURGE -H Fastly-Soft-Purge:1 https://cache.ruby-lang.org/#{INDEX_KEYS[name]}))
end

def update_index(name, upload:)
  s3 = Aws::S3::Resource.new(region: 'us-east-1')
  bucket = s3.bucket(BUCKET)
  name == 'index.json' ? create_binaries_index(bucket) : create_index(bucket)
  diff_index(name)
  unless upload
    STDERR.puts "dry run: #{name} generated locally. Pass --upload to publish it."
    return
  end
  upload_index(bucket, name)
  purge_fastly(name)
end

if __FILE__ == $0
  # Uploading is opt-in, so running this by hand to see what it would
  # produce cannot overwrite the published index.
  upload = ARGV.delete('--upload')
  unknown = ARGV - INDEX_KEYS.keys
  abort "unknown index: #{unknown.join(' ')}" unless unknown.empty?
  names = ARGV.empty? ? INDEX_KEYS.keys : ARGV
  names.each { |name| update_index(name, upload: upload) }
end

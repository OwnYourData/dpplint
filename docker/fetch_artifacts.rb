# Fetches the third-party artifact sets that dpp-criteria describes in
# artifacts/<id>.yaml ("Artifact sets" in its CRITERIA-FORMAT.md) when the
# image is built:
#
#   ruby docker/fetch_artifacts.rb <descriptions dir> <target dir>
#
# For each set it fetches every file from source.url and the licence text,
# rejects any whose SHA-256 differs from the description, and writes
# <target>/<id>/ with the files unchanged, LICENSE and ARTIFACTS.yaml (the
# description). Any failure ends the build.
require "yaml"
require "net/http"
require "uri"
require "digest"
require "fileutils"
require "date"

def fetch(url, limit = 5)
  raise "too many redirects for #{url}" if limit.zero?

  uri = URI(url)
  raise "not https: #{url}" unless uri.scheme == "https"

  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 20, read_timeout: 60) do |http|
    http.request(Net::HTTP::Get.new(uri))
  end
  case response
  when Net::HTTPSuccess then response.body
  when Net::HTTPRedirection then fetch(URI.join(url, response["location"]).to_s, limit - 1)
  else raise "#{url}: HTTP #{response.code}"
  end
end

def checked(url, sha256)
  body = fetch(url)
  actual = Digest::SHA256.hexdigest(body)
  raise "#{url}: SHA-256 #{actual}, expected #{sha256}" unless actual == sha256

  body
end

def safe_path(path)
  raise "unsafe path #{path}" if path.start_with?("/") || path.split("/").include?("..")

  path
end

source_dir, target_dir = ARGV
abort "usage: ruby docker/fetch_artifacts.rb <descriptions dir> <target dir>" unless source_dir && target_dir

Dir.glob(File.join(source_dir, "*.yaml")).sort.each do |file|
  set = YAML.safe_load_file(file, permitted_classes: [Date])
  id = set.fetch("id")
  raise "#{file}: id #{id} does not match the file name" unless File.basename(file, ".yaml") == id

  root = File.join(target_dir, safe_path(id))
  FileUtils.rm_rf(root)
  set.fetch("files").each do |f|
    path = File.join(root, safe_path(f.fetch("path")))
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, checked(set.dig("source", "url") + safe_path(f.fetch("source")), f.fetch("sha256")))
  end
  File.binwrite(File.join(root, "LICENSE"), checked(set.dig("licence", "text", "url"), set.dig("licence", "text", "sha256")))
  FileUtils.cp(file, File.join(root, "ARTIFACTS.yaml"))
  puts "artifacts #{id}: #{set['files'].size} files and the licence text, SHA-256 checked"
end

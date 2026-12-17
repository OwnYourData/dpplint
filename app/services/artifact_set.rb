# A third-party artifact set baked into the image (dpp-criteria artifacts/,
# "Artifact sets" in CRITERIA-FORMAT.md): its JSON Schemas by $id and the
# concepts of its SKOS concept schemes. docker/fetch_artifacts.rb puts each set
# into <artifacts_dir>/<id>/: the files unchanged, ARTIFACTS.yaml (the
# description from dpp-criteria) and LICENSE (the licence text).
class ArtifactSet
  class Missing < StandardError; end

  SCHEMA_GLOB = "**/*.schema.json".freeze
  VOCABULARY_GLOB = "vocabularies/*.ttl".freeze

  @cache = {}
  class << self
    def load(id, dir = Rails.configuration.x.dpplint.artifacts_dir)
      key = File.join(dir, id.to_s)
      @cache[key] ||= new(id, key)
    end

    def reset! = @cache.clear
  end

  attr_reader :id, :schemas, :concepts

  def initialize(id, root)
    raise Missing, "artifact set #{id} is not part of this image" unless id.to_s.match?(/\A[a-z0-9]+(-[a-z0-9.]+)*\z/) && File.directory?(root)

    @id = id
    @schemas = Dir.glob(File.join(root, SCHEMA_GLOB)).sort.to_h do |f|
      doc = JSON.parse(File.read(f))
      [doc["$id"].to_s, doc]
    end
    @concepts = Dir.glob(File.join(root, VOCABULARY_GLOB)).sort.each_with_object({}) do |f, h|
      self.class.skos_concepts(File.read(f, encoding: "UTF-8")).each { |scheme, list| (h[scheme] ||= Set.new).merge(list) }
    end
  end

  def schema(id) = @schemas[id]

  # Resolves $ref within the set only: a $ref to anything else is an error.
  def ref_resolver
    ->(uri) { @schemas.fetch(uri.to_s.sub(/#.*\z/, "")) { raise Missing, "#{uri} is not part of artifact set #{@id}" } }
  end

  # The concepts of each concept scheme in a Turtle file: the subjects typed
  # skos:Concept and their skos:inScheme, with the prefixes of the file. The
  # vocabularies of an artifact set are written one statement per subject, as
  # in the files of the publisher; nothing else of the file is read.
  def self.skos_concepts(text)
    prefixes = text.scan(/^@prefix\s+([A-Za-z0-9_-]*):\s*<([^>]+)>\s*\.\s*$/).to_h
    expand = lambda do |term|
      next term[1..-2] if term.start_with?("<")

      prefix, local = term.split(":", 2)
      prefixes.key?(prefix) ? prefixes[prefix] + local.to_s : nil
    end
    text.gsub(/^\s*#.*$/, "").split(/\.\s*\n/).each_with_object({}) do |statement, h|
      next unless statement.strip =~ /\A(\S+)\s+a\s+(?:[^;]*?,\s*)?skos:Concept\s*[;,]/

      subject = expand.call(Regexp.last_match(1))
      next unless subject

      statement.scan(/skos:inScheme\s+(<[^>]+>)/).flatten.each { |s| (h[expand.call(s)] ||= []) << subject }
    end
  end
end

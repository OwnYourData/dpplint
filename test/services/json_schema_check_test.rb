require "test_helper"

# check.type json_schema with the artifact set eu-dpp-1.0.0, which the image
# fetches when it is built (docker/fetch_artifacts.rb), and DPP-BAT-002 of the
# dpp-criteria commit in the image.
class JsonSchemaCheckTest < ActiveSupport::TestCase
  VECTORS = Rails.root.join("test/fixtures/files/json_schema/DPP-BAT-002")
  EU = "https://repository.product-passport.ec.europa.eu/".freeze

  def criterion = CriteriaCatalogue.new.all.find { |c| c["id"] == "DPP-BAT-002" }

  def lint(passport)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "bat"))
      File.write(File.join(dir, "bat", "DPP-BAT-002.yaml"), criterion.to_yaml)
      PassportLinter.new(catalogue: CriteriaCatalogue.new(dir, "test")).run(passport: passport)[:criteria].first
    end
  end

  def vectors(kind) = Dir[VECTORS.join(kind, "*.json")].sort
  def passport(kind, name) = JSON.parse(File.read(VECTORS.join(kind, "#{name}.json")))

  test "DPP-BAT-002 is a json_schema check on the artifact set eu-dpp-1.0.0" do
    assert_equal "json_schema", criterion.dig("check", "type")
    assert_equal "eu-dpp-1.0.0", criterion.dig("check", "artifacts")
  end

  test "the artifact set is in the image with its licence text and description" do
    root = File.join(Rails.configuration.x.dpplint.artifacts_dir, "eu-dpp-1.0.0")
    assert_match(/EUROPEAN UNION PUBLIC LICENCE v\. 1\.2/, File.read(File.join(root, "LICENSE")))
    assert_equal "EUPL-1.2", YAML.safe_load_file(File.join(root, "ARTIFACTS.yaml"), permitted_classes: [Date]).dig("licence", "spdx")
    set = ArtifactSet.load("eu-dpp-1.0.0")
    assert_equal 18, set.schemas.size
    assert_equal %w[batch item model], set.concepts["#{EU}core/vocabs/granularity-level"].map { |c| c.split("#").last }.sort
    assert_equal 3, set.concepts["#{EU}product/batteries/vocabs/battery-category"].size
    assert_operator set.concepts.values.sum(&:size), :>=, 290
  end

  test "valid vectors pass" do
    assert_operator vectors("valid").size, :>=, 4
    vectors("valid").each do |file|
      r = lint(JSON.parse(File.read(file)))
      assert_equal "passed", r[:result], "#{file}: #{r[:messages] || r[:reason]}"
    end
  end

  test "invalid vectors fail with exactly one finding" do
    assert_operator vectors("invalid").size, :>=, 6
    vectors("invalid").each do |file|
      r = lint(JSON.parse(File.read(file)))
      assert_equal "failed", r[:result], file
      assert_equal 1, r[:messages].size, "#{file}: #{r[:messages]}"
    end
  end

  test "a vocabulary of the publisher that the set does not contain gives a warning" do
    vectors("warning").each do |file|
      r = lint(JSON.parse(File.read(file)))
      assert_equal "warning", r[:result], "#{file}: #{r[:messages]}"
    end
  end

  test "the expanded full serialization and other versions are not evaluated" do
    assert_operator vectors("not_evaluated").size, :>=, 2
    vectors("not_evaluated").each do |file|
      r = lint(JSON.parse(File.read(file)))
      assert_equal %w[skipped not_evaluated], [r[:result], r[:reason_code]], file
    end
    assert_match(/expanded full serialization/, lint(passport("not_evaluated", "expanded-full-serialization"))[:reason])
  end

  test "passports without a battery content specification of the EU registry are not rated" do
    vectors("not_applicable").each do |file|
      r = lint(JSON.parse(File.read(file)))
      assert_equal %w[skipped not_applicable], [r[:result], r[:reason_code]], file
    end
  end

  test "a finding names the value, the error and the message code of the publisher" do
    m = lint(passport("invalid", "registrant-identity-missing"))[:messages].first
    assert_equal "violation", m[:severity]
    assert_match(/\A\(passport\): .*registrantIdentity.*\(SEM-BAT-MSG-0\d\d\)\z/, m[:message])
  end

  test "the alternatives of an anyOf are one finding" do
    m = lint(passport("invalid", "manufacturer-without-any-name"))[:messages]
    assert_equal 1, m.size
    assert_match(%r{\A/manufacturerIdentification: none of the alternatives holds: .*manufacturerName.*manufacturerTradeName.*manufacturerTrademark}, m.first[:message])
    assert_match(/\(SEM-BAT-MSG-001\)\z/, m.first[:message])
  end

  test "a value that is not a concept of its vocabulary is named with its pointer" do
    m = lint(passport("invalid", "battery-category-not-a-concept"))[:messages].first
    assert_equal "not a concept of the vocabulary it names: /batteryCategory #{EU}product/batteries/vocabs/battery-category#portableBattery", m[:message]
  end

  test "findings of the core schema are not reported" do
    p = passport("valid", "industrial").except("lastUpdate", "uniqueProductIdentifier")
    assert_equal "passed", lint(p)[:result]
  end

  test "a schema that is not part of the set is not evaluated" do
    check = criterion["check"].merge("schemas" => [{ "schema" => "#{EU}product/batteries/9.9.9/schemas/pub-batteries.schema.json" }])
    o = JsonSchemaCheck.new(check, passport("valid", "industrial")).outcome
    assert_equal "not_evaluated", o.code
    assert_match(/9\.9\.9.*is not part of artifact set eu-dpp-1\.0\.0/, o.skipped)
  end

  test "an artifact set that is not in the image is not evaluated" do
    o = JsonSchemaCheck.new(criterion["check"].merge("artifacts" => "eu-dpp-0.0.1"), passport("valid", "industrial")).outcome
    assert_equal ["not_evaluated", "artifact set eu-dpp-0.0.1 is not part of this image"], [o.code, o.skipped]
  end

  test "SKOS concepts are read with the prefixes of the file" do
    ttl = <<~TTL
      @prefix skos: <http://www.w3.org/2004/02/skos/core#>.
      @prefix colour: <https://example.org/vocabs/colour#>.
      <https://example.org/vocabs/colour> a skos:ConceptScheme;
          skos:hasTopConcept colour:red.
      colour:red a skos:Concept;
          skos:inScheme <https://example.org/vocabs/colour>.
      <https://example.org/vocabs/colour#blue> a skos:Concept;
          skos:inScheme <https://example.org/vocabs/colour>.
    TTL
    assert_equal({ "https://example.org/vocabs/colour" => ["https://example.org/vocabs/colour#red", "https://example.org/vocabs/colour#blue"] },
                 ArtifactSet.skos_concepts(ttl))
  end
end

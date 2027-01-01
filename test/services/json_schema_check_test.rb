require "test_helper"

# check.type json_schema with the artifact sets eu-dpp-1.0.0 and eu-dpp-2.0.0,
# which the image fetches when it is built (docker/fetch_artifacts.rb), and
# DPP-BAT-002 of the dpp-criteria commit in the image. The vectors eu-2.0.0-*
# are the public example passports of release 2.0.0 (tests/conforms/ of the
# artifacts, © European Union, CC BY 4.0): the valid ones unchanged, each
# invalid one with one change.
class JsonSchemaCheckTest < ActiveSupport::TestCase
  VECTORS = Rails.root.join("test/fixtures/files/json_schema/DPP-BAT-002")
  EU = "https://repository.product-passport.ec.europa.eu/".freeze
  EU2 = "#{EU}semantics/".freeze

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

  def release(id) = criterion.dig("check", "releases").find { |r| r["artifacts"] == id }

  test "DPP-BAT-002 is a json_schema check on releases 2.0.0 and 1.0.0" do
    assert_equal "json_schema", criterion.dig("check", "type")
    assert_equal %w[eu-dpp-2.0.0 eu-dpp-1.0.0], criterion.dig("check", "releases").map { |r| r["artifacts"] }
  end

  test "artifact set 2.0.0 is in the image with its licence text, codes and manifests" do
    root = File.join(Rails.configuration.x.dpplint.artifacts_dir, "eu-dpp-2.0.0")
    assert_match(/Attribution 4\.0 International/, File.read(File.join(root, "LICENSE")))
    assert_equal "CC-BY-4.0", YAML.safe_load_file(File.join(root, "ARTIFACTS.yaml"), permitted_classes: [Date]).dig("licence", "spdx")
    set = ArtifactSet.load("eu-dpp-2.0.0")
    assert_equal 18, set.schemas.size
    assert set.code?("#{EU2}core/vocabs/measurement-unit", "ampereHour")
    assert set.code?("#{EU2}core/vocabs/measurement-unit", "AMPEREHOUR")
    refute set.code?("#{EU2}core/vocabs/measurement-unit", "Ah")
    assert_nil set.code?("#{EU2}core/vocabs/no-such-vocabulary", "x")
    assert_equal %w[CORE PRODUCT_GROUP SUB_PRODUCT_GROUP SUB_PRODUCT_GROUP SUB_PRODUCT_GROUP],
                 set.manifests.values.map { |m| m["layer"] }.sort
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
    assert_operator vectors("valid").size, :>=, 7
    vectors("valid").each do |file|
      r = lint(JSON.parse(File.read(file)))
      assert_equal "passed", r[:result], "#{file}: #{r[:messages] || r[:reason]}"
    end
  end

  test "invalid vectors fail with exactly one finding" do
    assert_operator vectors("invalid").size, :>=, 14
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

  test "the example passports of release 2.0.0 pass for all three subgroups" do
    %w[evb ind lmt].each do |sub|
      r = lint(passport("valid", "eu-2.0.0-#{sub}"))
      assert_equal "passed", r[:result], "#{sub}: #{r[:messages] || r[:reason]}"
      assert_equal ["eu-dpp-2.0.0"], r[:artifacts], "#{sub}: the result names the release it was checked against"
    end
  end

  test "release 2.0.0 findings carry the codes of the registry" do
    {
      "eu-2.0.0-category-not-of-subgroup" => %r{\A/batteryCategory: .*\(SEM-BAT-MSG-009\)\z},
      "eu-2.0.0-country-not-alpha-2" => %r{\A/manufacturingPlace/manufacturingCountry: .*\(SEM-BAT-MSG-019\)\z},
      "eu-2.0.0-document-without-checksum" => %r{\A/euDeclarationOfConformity: .*\(SEM-BAT-MSG-045\)\z},
      "eu-2.0.0-other-chemistry-without-description" => %r{\A/batteryChemistry/1: .*otherValue.*\(SEM-BAT-MSG-023\)\z},
      "eu-2.0.0-registrant-identity-missing" => /\A\(passport\): .*registrantIdentity.*\(SEM-BAT-MSG-089\)\z/
    }.each do |name, pattern|
      assert_match pattern, lint(passport("invalid", name))[:messages].first[:message], name
    end
  end

  test "release 2.0.0 codes must be notations of their vocabulary" do
    {
      "eu-2.0.0-unit-not-a-code" => "not a code of #{EU2}core/vocabs/measurement-unit: /batteryWeight/unit kg (SEM-COM-MSG-010)",
      "eu-2.0.0-chemistry-not-a-code" => "not a code of #{EU2}products/batteries/vocabs/battery-chemistry: /batteryChemistry/0/value lithiumIonXYZ (SEM-BAT-MSG-023)",
      "eu-2.0.0-critical-raw-material-not-a-code" => "not a code of #{EU2}core/vocabs/critical-raw-material: /criticalRawMaterials/1 unobtainium (SEM-BAT-MSG-026)"
    }.each do |name, message|
      assert_equal [message], lint(passport("invalid", name))[:messages].map { |m| m[:message] }, name
    end
  end

  test "a 1.0.0 passport is checked against release 1.0.0" do
    r = lint(passport("valid", "industrial"))
    assert_equal "passed", r[:result]
    assert_equal ["eu-dpp-1.0.0"], r[:artifacts]
    p = passport("valid", "industrial")
    p["contentSpecificationIds"] = ["#{EU2}core/2.0.0", "#{EU2}products/batteries/2.0.0", "#{EU2}products/batteries/subgroups/ind/2.0.0"]
    refute_equal "passed", lint(p)[:result], "a 1.0.0 passport that claims 2.0.0 is checked against 2.0.0"
  end

  test "code paths select members at any depth and items of arrays" do
    doc = { "a" => { "unit" => "x", "b" => [{ "unit" => "y" }] }, "list" => [{ "value" => "v" }, { "value" => "w" }], "unit" => "z" }
    assert_equal [["/unit", "z"], ["/a/unit", "x"], ["/a/b/0/unit", "y"]].sort, JsonSchemaCheck::CodePath.parse("$..unit").values(doc).sort
    assert_equal [["/list/0/value", "v"], ["/list/1/value", "w"]], JsonSchemaCheck::CodePath.parse("$.list[*].value").values(doc)
    assert_nil JsonSchemaCheck::CodePath.parse("$.list[0]")
    assert_nil JsonSchemaCheck::CodePath.parse("unit")
  end

  test "findings of the core schema are not reported" do
    p = passport("valid", "industrial").except("lastUpdate", "uniqueProductIdentifier")
    assert_equal "passed", lint(p)[:result]
  end

  test "a schema that is not part of the set is not evaluated" do
    r10 = release("eu-dpp-1.0.0").merge("schemas" => [{ "schema" => "#{EU}product/batteries/9.9.9/schemas/pub-batteries.schema.json" }])
    o = JsonSchemaCheck.new(criterion["check"].merge("releases" => [r10]), passport("valid", "industrial")).outcome
    assert_equal "not_evaluated", o.code
    assert_match(/9\.9\.9.*is not part of artifact set eu-dpp-1\.0\.0/, o.skipped)
  end

  test "an artifact set that is not in the image is not evaluated" do
    r10 = release("eu-dpp-1.0.0").merge("artifacts" => "eu-dpp-0.0.1")
    o = JsonSchemaCheck.new(criterion["check"].merge("releases" => [r10]), passport("valid", "industrial")).outcome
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
    concepts = ArtifactSet.skos_concepts(ttl)
    assert_equal ["https://example.org/vocabs/colour"], concepts.keys
    assert_equal ["https://example.org/vocabs/colour#red", "https://example.org/vocabs/colour#blue"], concepts.values.first.map { |c| c[:iri] }
  end

  test "SKOS notations are read, also after a full stop inside a string" do
    ttl = <<~TTL
      @prefix skos: <http://www.w3.org/2004/02/skos/core#> .
      @prefix unit: <https://example.org/vocabs/unit#> .
      unit:metre
          a skos:Concept ;
          skos:notation "metre" ;
          skos:definition """A length.
      Ends with a full stop."""@en ;
          skos:inScheme <https://example.org/vocabs/unit> .
      unit:second a skos:Concept ; skos:notation "second" ; skos:definition "Time. Again." ; skos:inScheme <https://example.org/vocabs/unit> .
    TTL
    list = ArtifactSet.skos_concepts(ttl)["https://example.org/vocabs/unit"]
    assert_equal [%w[metre], %w[second]], list.map { |c| c[:notations] }
  end
end

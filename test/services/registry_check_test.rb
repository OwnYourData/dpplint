require "test_helper"

# check.type registry: the requirements of the EU DPP registry on the passport
# it retrieves. content_specifications uses the release manifests of the
# artifact set eu-dpp-2.0.0 in the image; the retrieval rules use a resolver
# that answers from a table instead of the network.
class RegistryCheckTest < ActiveSupport::TestCase
  UPI = "https://dpp.example.org/01/09520123456788/21/0001".freeze
  EU2 = "https://repository.product-passport.ec.europa.eu/semantics/".freeze
  IND = ["#{EU2}core/2.0.0", "#{EU2}products/batteries/2.0.0", "#{EU2}products/batteries/subgroups/ind/2.0.0"].freeze
  NOW = Time.utc(2026, 12, 30)

  class FakeResolver
    attr_reader :heads

    def initialize(get:, head: nil) = (@get, @head, @heads = get, head, 0)

    def get(_url, accept: nil)
      raise "unexpected Accept #{accept}" unless accept == "application/json"

      @get
    end

    def head(_url)
      @heads += 1
      @head || HttpResolver::Response.new(url: UPI, status: 200, headers: {}, redirects: [])
    end
  end

  def response(status: 200, body: { "uniqueProductIdentifier" => UPI }.to_json, redirects: [], error: nil, type: "application/json")
    HttpResolver::Response.new(url: redirects.last || UPI, status: status, content_type: type, body: body, headers: {},
                               redirects: redirects, error: error)
  end

  def outcome(check, passport: {}, get: response, head: nil, product_id: UPI)
    RegistryCheck.new(check, passport, product_id: product_id, resolver: FakeResolver.new(get: get, head: head), now: NOW).outcome
  end

  def messages(*args, **kw) = outcome(*args, **kw).messages.map { |m| [m[:severity], m[:message]] }

  def specs(ids) = { "type" => "registry", "rule" => "content_specifications", "artifacts" => ["eu-dpp-2.0.0"] }.then { |c| messages(c, passport: { "contentSpecificationIds" => ids }) }

  test "the DPP-REG criteria of the registry use check type registry" do
    ids = CriteriaCatalogue.new.all.select { |c| c.dig("check", "type") == "registry" }.map { |c| c["id"] }
    assert_equal %w[DPP-REG-025 DPP-REG-026 DPP-REG-027 DPP-REG-028 DPP-REG-029], ids.sort
  end

  test "core, product group and subgroup of release 2.0.0 pass" do
    assert_empty specs(IND)
  end

  test "content_specifications names the artifact sets whose manifests it used" do
    check = { "type" => "registry", "rule" => "content_specifications", "artifacts" => ["eu-dpp-2.0.0"] }
    assert_equal ["eu-dpp-2.0.0"], outcome(check, passport: { "contentSpecificationIds" => IND }).artifacts
    assert_nil outcome(check, passport: { "contentSpecificationIds" => ["https://example.org/other/1.0"] }).artifacts
    assert_nil outcome({ "type" => "registry", "rule" => "product_identifier", "path" => "$.uniqueProductIdentifier" },
                       passport: { "uniqueProductIdentifier" => UPI }).artifacts
  end

  test "a missing subgroup, core or product group is a violation" do
    assert_match(/requires a subgroup release \(evb, ind, lmt\)/, specs(IND.first(2)).first.last)
    assert_equal [["violation", "contentSpecificationIds names no core release"]], specs(IND.drop(1))
    assert_includes specs([IND.first, IND.last]).map(&:last), "contentSpecificationIds names no product group release"
  end

  test "a release the manifests do not know gives a warning, nothing more" do
    old = ["https://repository.product-passport.ec.europa.eu/core/1.0.0", "https://repository.product-passport.ec.europa.eu/product/batteries/1.0.0"]
    m = specs(old)
    assert_equal %w[warning warning], m.map(&:first)
    assert_match(%r{product/batteries/1\.0\.0 is not a release in eu-dpp-2\.0\.0; the registry rejects}, m.last.last)
  end

  test "a release before its validity is a violation" do
    check = { "type" => "registry", "rule" => "content_specifications", "artifacts" => ["eu-dpp-2.0.0"] }
    o = RegistryCheck.new(check, { "contentSpecificationIds" => IND }, now: Time.utc(2026, 11, 1)).outcome
    assert_equal 3, o.messages.count { |m| m[:message].include?("is valid only from 2026-11-26") }
  end

  test "version ranges of the manifests" do
    assert RegistryCheck::SemverRange.include?(">=2.0.0 <3.0.0", "2.4.1")
    refute RegistryCheck::SemverRange.include?(">=2.0.0 <3.0.0", "3.0.0")
    refute RegistryCheck::SemverRange.include?(">=2.0.0 <3.0.0", "1.9.9")
  end

  test "redirects: at most max_redirects, none from HTTPS to HTTP" do
    check = { "type" => "registry", "rule" => "redirects", "max_redirects" => 3 }
    hops = %w[https://a.example/1 https://a.example/2 https://a.example/3]
    assert_empty messages(check, get: response(redirects: hops))
    m = messages(check, get: response(redirects: hops + ["https://a.example/4"]))
    assert_equal "violation", m.first.first
    assert_match(/\A4 redirects to the passport, the registry follows at most 3/, m.first.last)
    assert_match(/more than 5 redirects; the registry follows at most 3/,
                 messages(check, get: response(error: "more than 5 redirects", redirects: %w[https://x/1 https://x/2 https://x/3 https://x/4 https://x/5])).first.last)
    assert_equal [["violation", "redirect from HTTPS to HTTP: #{UPI} -> http://a.example/1"]], messages(check, get: response(redirects: ["http://a.example/1"]))
  end

  test "size: the body of the passport as delivered" do
    check = { "type" => "registry", "rule" => "size", "max_bytes" => 10 }
    assert_empty messages(check, get: response(body: "{}"))
    assert_equal [["violation", "the passport has 11 bytes, more than 10"]], messages(check, get: response(body: '{"a":"bcd"}'))
  end

  test "default representation: compressed, and HEAD" do
    check = { "type" => "registry", "rule" => "default_representation", "serialization" => "compressed" }
    assert_empty messages(check)
    m = messages(check, get: response(body: { "elements" => [] }.to_json))
    assert_match(/expanded full serialization/, m.first.last)
    assert_match(/not a JSON object/, messages(check, get: response(body: "<html></html>", type: "text/html")).first.last)
    head = HttpResolver::Response.new(url: UPI, status: 405, headers: {}, redirects: [])
    assert_equal [["warning", "HEAD at the product identifier answers HTTP 405"]], messages(check, head: head)
  end

  test "product identifier: as requested" do
    check = { "type" => "registry", "rule" => "product_identifier", "path" => "$.uniqueProductIdentifier" }
    assert_empty messages(check, passport: { "uniqueProductIdentifier" => UPI })
    assert_match(/is "https:\/\/other\.example\/1", the passport was requested by/,
                 messages(check, passport: { "uniqueProductIdentifier" => "https://other.example/1" }).first.last)
    assert_equal [["violation", "$.uniqueProductIdentifier is missing"]], messages(check, passport: {})
  end

  test "retrieval rules need a product identifier and a retrieved passport" do
    check = { "type" => "registry", "rule" => "size", "max_bytes" => 10 }
    o = outcome(check, product_id: nil)
    assert_equal ["needs a product identifier", "not_evaluated"], [o.skipped, o.code]
    o = outcome(check, get: response(error: "retrieval failed: timeout (test)"))
    assert_equal "not_evaluated", o.code
  end
end

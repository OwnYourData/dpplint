require "test_helper"

class PassportFetcherTest < ActiveSupport::TestCase
  include SigningHelper

  UPI = "https://dpp.example.org/01/09520123456788/21/0001".freeze

  # Answers GET requests by Accept header instead of the network.
  class FakeResolver
    def initialize(responses) = @responses = responses

    def get(_url, accept: nil)
      status, type, body = @responses.fetch(accept) { [406, "text/plain", ""] }
      HttpResolver::Response.new(url: UPI, status: status, content_type: type, body: body)
    end
  end

  def passport = { "uniqueProductIdentifier" => UPI, "economicOperatorId" => did_key }

  test "JSON passport without JWS" do
    result = PassportFetcher.new(FakeResolver.new("application/json" => [200, "application/json", passport.to_json])).fetch(UPI)
    assert_equal UPI, result.json["uniqueProductIdentifier"]
    assert_nil result.jws
  end

  test "JWS offered by content negotiation is kept next to the JSON passport" do
    jws = sign_jws(passport, kid: "#{did_key}##{key_multibase}")
    resolver = FakeResolver.new("application/json" => [200, "application/json", passport.to_json],
                                Jws::ACCEPT => [200, "application/vc+jwt", jws])
    result = PassportFetcher.new(resolver).fetch(UPI)
    assert_equal jws, result.jws.compact
    refute result.jws_only
    assert_equal "json and jws", result.info[:securedAs]
  end

  test "JWS delivered instead of JSON becomes the passport" do
    jws = sign_jws(passport, kid: "#{did_key}##{key_multibase}")
    result = PassportFetcher.new(FakeResolver.new("application/json" => [200, "application/vc+jwt", jws])).fetch(UPI)
    assert_equal UPI, result.json["uniqueProductIdentifier"]
    assert result.jws_only
  end

  test "server ignoring the JOSE Accept header gives no JWS" do
    resolver = FakeResolver.new("application/json" => [200, "application/json", passport.to_json],
                                Jws::ACCEPT => [200, "application/json", passport.to_json])
    assert_nil PassportFetcher.new(resolver).fetch(UPI).jws
  end

  # Answers GET requests by URL and Accept header; requests are recorded.
  class UrlResolver
    attr_reader :requests

    def initialize(responses) = (@responses, @requests = responses, [])

    def get(url, accept: nil)
      @requests << [url, accept]
      status, type, body = @responses.fetch([url, accept]) { [406, "text/plain", ""] }
      HttpResolver::Response.new(url: url, status: status, content_type: type, body: body)
    end
  end

  FULL = "#{UPI}?representation=full".freeze

  def full_passport = passport.merge("elements" => [{ "elementId" => "weight", "objectType" => "SingleValuedDataElement", "value" => 1 }])

  test "compressed by default: the full representation and the JWS are requested with representation=full" do
    jws = sign_jws(full_passport, kid: "#{did_key}##{key_multibase}")
    resolver = UrlResolver.new([UPI, "application/json"] => [200, "application/json", passport.to_json],
                               [FULL, "application/json"] => [200, "application/json", full_passport.to_json],
                               [FULL, Jws::ACCEPT] => [200, "application/vc+jwt", jws])
    result = PassportFetcher.new(resolver).fetch(UPI)
    assert_equal passport, result.json
    assert_equal full_passport, result.full.json
    assert_equal full_passport.to_json.b, result.full.raw
    assert_equal FULL, result.info[:fullRepresentation]
    assert_equal jws, result.jws.compact
    assert_equal "json and jws", result.info[:securedAs]
    assert_equal [[UPI, "application/json"], [FULL, "application/json"], [UPI, Jws::ACCEPT], [FULL, Jws::ACCEPT]], resolver.requests
  end

  test "a passport delivered in the full serialization is not requested again" do
    resolver = UrlResolver.new([UPI, "application/json"] => [200, "application/json", full_passport.to_json])
    result = PassportFetcher.new(resolver).fetch(UPI)
    assert_nil result.full
    assert_equal [[UPI, "application/json"], [UPI, Jws::ACCEPT]], resolver.requests
  end

  test "a service that ignores representation=full gives no full representation" do
    resolver = UrlResolver.new([UPI, "application/json"] => [200, "application/json", passport.to_json],
                               [FULL, "application/json"] => [200, "application/json", passport.to_json])
    result = PassportFetcher.new(resolver).fetch(UPI)
    assert_nil result.full
    assert_nil result.info[:fullRepresentation]
  end

  test "a JWS delivered without representation=full is not requested again" do
    jws = sign_jws(passport, kid: "#{did_key}##{key_multibase}")
    resolver = UrlResolver.new([UPI, "application/json"] => [200, "application/json", passport.to_json],
                               [UPI, Jws::ACCEPT] => [200, "application/vc+jwt", jws])
    result = PassportFetcher.new(resolver).fetch(UPI)
    assert_equal jws, result.jws.compact
    refute_includes resolver.requests, [FULL, Jws::ACCEPT]
  end
end

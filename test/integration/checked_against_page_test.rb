require "test_helper"

# The block "Checked against" on the start page (and, below the result, on the
# result page), from CHECKED_AGAINST.json; here a copy of such a file.
class CheckedAgainstPageTest < ActionDispatch::IntegrationTest
  FILE = Rails.root.join("test/fixtures/files/checked_against.json").to_s
  NOTICE = "Results of automated checks only. They are no certification and establish no presumption of conformity.".freeze

  setup do
    @config = Rails.configuration.x.dpplint
    @previous = @config.checked_against_file
    @config.checked_against_file = FILE
    CheckedAgainst.reset!
  end

  teardown do
    @config.checked_against_file = @previous
    CheckedAgainst.reset!
  end

  def block
    get "/"
    assert_response :success
    response.body[%r{<section class="checked".*?</section>}m]
  end

  def data = JSON.parse(File.read(FILE))

  test "the block names the criteria commit with its date and links, at most four lines and the notice" do
    b = block
    assert b, "block on the start page"
    commit = data.dig("criteria", "commit")
    assert_includes b, %(<h2 id="checked-against">Checked against</h2>)
    assert_includes b, %(<a href="https://github.com/OwnYourData/dpp-criteria/tree/#{commit}">dpp-criteria #{commit[0, 7]}</a> of 30 December 2026)
    assert_includes b, %(<a href="https://github.com/OwnYourData/dpp-criteria/blob/#{commit}/criteria/README.md">list of criteria</a>)
    assert_operator b.scan("<li>").size, :<=, 4
    assert_includes b, %(<p class="notice">#{NOTICE}</p>)
  end

  test "the block names the releases of the EU artifacts with dates, the guidance and the standards" do
    b = block.gsub(/\s+/, " ")
    commit = data.dig("criteria", "commit")
    assert_includes b, "<li>DPP Registry – Semantic Data Artifacts:"
    assert_includes b, %(<a href="https://github.com/OwnYourData/dpp-criteria/blob/#{commit}/artifacts/eu-dpp-2.0.0.yaml">release 2.0.0</a> of 17 December 2026;)
    assert_includes b, "release 1.0.0</a> of 30 October 2026, for passports that name it"
    assert_includes b, %(published by the <a href="https://single-market-economy.ec.europa.eu/single-market/digital-product-passport/resources-documentation_en">European Commission</a>)
    assert_match %r{Battery passport data points: <a href="https://single-market-economy\.ec\.europa\.eu/document/download/[^"]+">European Commission, Guidance Document: Digital Batteries Passport – data points by category, version 5 of 23 December 2026</a>}, b
    assert_includes b, "Harmonised standards named in the criteria: EN 18216:2026, EN 18219:2026"
  end

  test "the block follows the results on the page" do
    get "/"
    body = response.body
    assert body.index('<div id="result">') < body.index('<section class="checked"'), "below the result"
    assert body.index('<section class="checked"') < body.index("</main>"), "inside main"
  end

  test "without CHECKED_AGAINST.json the page has no block" do
    @config.checked_against_file = "/nonexistent/CHECKED_AGAINST.json"
    CheckedAgainst.reset!
    assert_nil block
  end

  test "version reports what the image checks against" do
    get "/version"
    assert_equal data, JSON.parse(response.body)["checkedAgainst"]
  end
end

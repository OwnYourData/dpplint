require "test_helper"

# What the image checks against (CHECKED_AGAINST.json, written by
# scripts/checked_against.rb of dpp-criteria); here a copy of such a file.
class CheckedAgainstTest < ActiveSupport::TestCase
  FILE = Rails.root.join("test/fixtures/files/checked_against.json").to_s

  def checked = CheckedAgainst.new(FILE)

  test "reads criteria, artifact sets newest first, guidance and standards" do
    c = checked
    assert c.available?
    assert_match(/\A[0-9a-f]{40}\z/, c.criteria["commit"])
    assert_equal %w[eu-dpp-2.0.0 eu-dpp-1.0.0], c.artifacts.map { |a| a["id"] }
    assert_equal [["European Commission", "DPP Registry – Semantic Data Artifacts"]], c.artifact_groups.keys
    assert_equal ["Battery passport data points"], c.guidance.map { |g| g["label"] }
    assert_includes c.standards, "EN 18223:2026"
  end

  test "the API field adds, for a passport, the artifact sets it was checked against" do
    assert_equal checked.data, checked.to_api
    passport = checked.to_api(%w[eu-dpp-2.0.0 eu-dpp-2.0.0 unknown])
    assert_equal ["2.0.0"], passport.dig("passport", "artifacts").map { |a| a["version"] }
    assert_equal [], checked.to_api([]).dig("passport", "artifacts")
  end

  test "without the file there is nothing to show" do
    missing = CheckedAgainst.new("/nonexistent/CHECKED_AGAINST.json")
    refute missing.available?
    assert_nil missing.to_api(%w[eu-dpp-2.0.0])
    assert_empty missing.artifact_groups
  end

  test "dates are written out" do
    assert_equal "17 December 2026", CheckedAgainst.date_text("2026-12-17")
    assert_equal "30 December 2026", CheckedAgainst.date_text("2026-12-30T15:32:30+01:00")
    assert_equal "1 January 2027", CheckedAgainst.date_text("2027-01-01")
  end
end

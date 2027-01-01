# What this image checks against: CHECKED_AGAINST.json, which
# scripts/checked_against.rb of dpp-criteria writes from the checkout the image
# is built with ("What results are checked against" in its CRITERIA-FORMAT.md):
# the criteria at their commit with its date and links, the artifact sets the
# criteria name (newest first), the guidance documents the data points name
# and the harmonised standards the criteria name. Nothing of it is kept by
# hand here.
#
# The API returns it as `checkedAgainst` in /version and with every check;
# with a check, `passport.artifacts` lists the artifact sets that criteria of
# this passport were checked against. Without the file (outside the image)
# there is nothing to show and the field is null.
class CheckedAgainst
  MONTHS = %w[January February March April May June July August September October November December].freeze

  class << self
    def current = @current ||= new(Rails.configuration.x.dpplint.checked_against_file)
    def reset! = @current = nil

    # "2026-12-17" or an ISO 8601 time -> "17 December 2026"
    def date_text(value)
      date = Date.parse(value.to_s)
      "#{date.day} #{MONTHS[date.month - 1]} #{date.year}"
    rescue Date::Error
      value.to_s
    end
  end

  attr_reader :data

  def initialize(path)
    @data = File.file?(path.to_s) ? JSON.parse(File.read(path, encoding: "UTF-8")) : nil
  rescue JSON::ParserError
    @data = nil
  end

  def available? = !@data.nil?
  def criteria = @data&.fetch("criteria", nil)
  def artifacts = Array(@data&.dig("artifacts"))
  def guidance = Array(@data&.dig("guidance"))
  def standards = Array(@data&.dig("standards"))
  def artifact(id) = artifacts.find { |a| a["id"] == id }

  # Artifact sets by publisher and name, each group newest first; the first of
  # a group is the current release, the others are checked for passports that
  # name them.
  def artifact_groups = artifacts.group_by { |a| [a["publisher"], a["name"]] }

  # The API field: the file, and with `applied` (ids of artifact sets) the
  # part for one passport.
  def to_api(applied = nil)
    return nil unless @data
    return @data if applied.nil?

    @data.merge("passport" => { "artifacts" => applied.uniq.filter_map { |id| artifact(id) } })
  end
end

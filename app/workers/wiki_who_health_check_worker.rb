# frozen_string_literal: true

# Exercise WhoColor itself. The server's /healthz can succeed without any highlighting.
class WikiWhoHealthCheckWorker
  include Sidekiq::Worker
  sidekiq_options queue: 'default', retry: false

  # A small public revision with known highlights. The cutoff predates the first edit
  # so that a successful response should always include an attributed passage.
  REVISION_ID = 744_563_761
  URL = "https://wikiwho-rs.wmcloud.org/en/whocolor/v1.0.0-beta/Meeting_at_Night/#{REVISION_ID}/"

  class CheckFailed < StandardError; end

  def perform
    result = fetch
    # HTTP 200 covers both work in progress and permanently rejected revisions.
    if pending?(result)
      sleep 1
      result = fetch
      raise CheckFailed, 'WhoColor still processing after retry' if pending?(result)
    end

    raise CheckFailed, 'WhoColor did not return a result' unless result['success'] == true
    raise CheckFailed, 'Unexpected WhoColor revision' unless result['rev_id'] == REVISION_ID
    raise CheckFailed, 'No matching editor highlights' unless highlighted?(result)
  end

  private

  def pending?(result)
    result['success'] == false && result['info'].to_s.include?('available soon')
  end

  def fetch
    response = Faraday.get(URL, { origin: '*', since: '2013-10-01' }) do |request|
      request.headers['User-Agent'] = ENV['user_agent']
      request.options.open_timeout = 5
      request.options.timeout = 30 # WhoColor can wait up to 25 seconds before returning "pending".
    end
    raise CheckFailed, "WhoColor HTTP #{response.status}" unless response.status == 200

    result = JSON.parse(response.body.to_s)
    raise CheckFailed, 'Expected a WhoColor object' unless result.is_a?(Hash)
    result
  rescue JSON::ParserError
    # ProcessHealthCheck displays the exception message. Keep response bodies out of it.
    raise CheckFailed, 'Invalid WhoColor JSON'
  end

  def highlighted?(result)
    html = result['extended_html']
    tokens = result['tokens']
    return false unless html.is_a?(String) && tokens.is_a?(Array)

    # This revision has attributed prose. Hidden descriptions and punctuation
    # alone would leave the article looking unhighlighted.
    article = Nokogiri::HTML.fragment(html)
    article.css('.shortdescription, [hidden]').remove

    # A span's token-N points to tokens[N], where element 5 is the editor ID.
    article.css('p span.editor-token').any? do |span|
      index = span['id'].to_s[/\Atoken-(\d+)\z/, 1]
      next false unless index && span.text.match?(/[[:alpha:]]/)
      token = tokens[index.to_i]
      editor = span['class'][/\Aeditor-token token-editor-(\d+)\z/, 1]
      editor && token.is_a?(Array) && token[5] == editor
    end
  end
end

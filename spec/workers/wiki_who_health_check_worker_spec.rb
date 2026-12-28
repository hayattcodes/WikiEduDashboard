# frozen_string_literal: true

require 'rails_helper'
require "#{Rails.root}/lib/process_health_middleware"

describe WikiWhoHealthCheckWorker do
  let(:worker) { described_class.new }
  let(:url) do
    'https://wikiwho-rs.wmcloud.org/en/whocolor/v1.0.0-beta/Meeting_at_Night/744563761/'
  end
  let(:request) { stub_request(:get, url).with(query: { origin: '*', since: '2013-10-01' }) }
  let(:highlight) do
    '<p><span class="editor-token token-editor-123" id="token-1">Night</span></p>'
  end
  let(:result) do
    { success: true, rev_id: 744_563_761, extended_html: highlight,
      tokens: [[0, 'the', 1, [], [], '456', 0], [0, 'night', 2, [], [], '123', 0]] }
  end
  let(:processing) { { success: false, info: 'It will be available soon.' }.to_json }

  it 'accepts an attributed passage matching its token in the requested revision' do
    request.to_return(body: result.to_json)
    worker.perform
    expect(request).to have_been_requested.once
  end

  it 'allows a pending HTTP 200 to recover within the same check' do
    allow(worker).to receive(:sleep)
    request.to_return({ body: processing }, { body: result.to_json })
    worker.perform
    expect(request).to have_been_requested.twice
  end

  it 'fails after a single retry when the response stays pending' do
    allow(worker).to receive(:sleep)
    request.to_return(body: processing)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /still processing/)
    expect(request).to have_been_requested.twice
  end

  it 'does not retry a rejected revision' do
    request.to_return(body: { success: false, info: 'Detected as vandalism' }.to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed)
    expect(request).to have_been_requested.once
  end

  it 'does not hammer a rate-limited server' do
    request.to_return(status: 429)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /HTTP 429/)
    expect(request).to have_been_requested.once
  end

  it 'propagates connection failures to the health middleware' do
    request.to_timeout
    expect { worker.perform }.to raise_error(Faraday::ConnectionFailed)
  end

  it 'propagates read timeouts to the health middleware' do
    request.to_raise(Net::ReadTimeout)
    expect { worker.perform }.to raise_error(Faraday::TimeoutError)
  end

  it 'keeps invalid response bodies out of the error message' do
    request.to_return(body: '<html>upstream details</html>')
    expect { worker.perform }.to raise_error(described_class::CheckFailed, 'Invalid WhoColor JSON')
  end

  it 'rejects JSON of the wrong shape' do
    request.to_return(body: '[]')
    expect { worker.perform }.to raise_error(described_class::CheckFailed)
  end

  it 'requires an explicit success even if the highlight data looks valid' do
    request.to_return(body: result.merge(success: 'false').to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed)
  end

  it 'rejects a highlight without token data' do
    request.to_return(body: result.except(:tokens).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'rejects a successful response for a different revision' do
    request.to_return(body: result.merge(rev_id: 123).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /revision/)
  end

  it 'rejects a highlight confined to a hidden short description' do
    html = %(<div class="shortdescription" style="display:none">#{highlight}</div>)
    request.to_return(body: result.merge(extended_html: html + '<p>Night</p>').to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'rejects a highlight inside a hidden element' do
    html = "<section hidden>#{highlight}</section><p>Night</p>"
    request.to_return(body: result.merge(extended_html: html).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'accepts highlighted prose alongside a hidden description' do
    description = highlight.sub('123', '456').sub('token-1', 'token-0').sub('Night', 'The')
    html = %(<div class="shortdescription">#{description}</div>#{highlight})
    request.to_return(body: result.merge(extended_html: html).to_json)
    worker.perform
    expect(request).to have_been_requested.once
  end

  it 'rejects punctuation as the only highlighted text' do
    html = highlight.sub('Night', '"')
    result[:tokens][1][1] = '"'
    request.to_return(body: result.merge(extended_html: html).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'rejects an editor span with no text' do
    request.to_return(body: result.merge(extended_html: highlight.sub('Night', '')).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'checks the indexed token rather than accepting any editor from the response' do
    html = highlight.sub('id="token-1"', 'id="token-0"')
    request.to_return(body: result.merge(extended_html: html).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'rejects plain article HTML without highlights' do
    request.to_return(body: result.merge(extended_html: '<p>Night</p>').to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'requires the editor to match the indexed token, even for overlapping IDs' do
    request.to_return(body: result.merge(extended_html: highlight.sub('123', '1230')).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'rejects a highlight pointing outside the token list' do
    html = highlight.sub('id="token-1"', 'id="token-2"')
    request.to_return(body: result.merge(extended_html: html).to_json)
    expect { worker.perform }.to raise_error(described_class::CheckFailed, /highlights/)
  end

  it 'reports a failed check, recovery and missed runs through the existing health registry' do
    request.to_return({ status: 503 }, { body: result.to_json })
    run = -> { ProcessHealthMiddleware.new.call(worker, {}, 'default') { worker.perform } }
    status = lambda do
      AssessProcessHealth.new.rows.find { |row| row.entry.key == described_class.name }.status
    end

    expect { run.call }.to raise_error(described_class::CheckFailed, /HTTP 503/)
    expect(status.call).to eq(:failing)
    run.call
    expect(status.call).to eq(:ok)
    travel 46.minutes do
      expect(status.call).to eq(:stale)
    end
  end
end

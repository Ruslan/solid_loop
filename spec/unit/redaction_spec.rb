require "rails_helper"

RSpec.describe SolidLoop::Redaction do
  describe ".redact_credentials" do
    it "masks header-form credentials" do
      expect(described_class.redact_credentials("Authorization: Bearer sk-secret\nnext"))
        .to eq("Authorization: [REDACTED]\nnext")
      expect(described_class.redact_credentials("x-api-key: sk-secret")).to eq("x-api-key: [REDACTED]")
    end

    it "masks key-bearing query parameters — the Gemini dialect's auth" do
      redacted = described_class.redact_credentials(
        "Faraday::ServerError: the server responded with status 503 for " \
        "https://generativelanguage.googleapis.com/v1beta/models/x:generateContent?key=AIzaSyTOPSECRET"
      )

      expect(redacted).to include("?key=[REDACTED]")
      expect(redacted).not_to include("AIzaSyTOPSECRET")
    end

    it "leaves innocuous text alone" do
      expect(described_class.redact_credentials("HTTP 429: rate limited")).to eq("HTTP 429: rate limited")
    end
  end

  # The regression this closes: EventLogging redacted its wire log while
  # ErrorHandling wrote the raw exception message straight onto the loop, so a
  # Gemini URL key reached `error_message` and from there the admin UI.
  describe "the persisted error text" do
    let(:loop_record) { create(:solid_loop_loop, status: :running) }

    it "is redacted before it reaches loop.error_message" do
      env = SolidLoop::Pipeline::Context.new(
        loop_id: loop_record.id, execution_token: loop_record.execution_token
      )

      failing = ->(_e) { raise Faraday::ServerError, "503 for https://gemini.local/v1?key=AIzaLEAK" }
      SolidLoop::Middlewares::ErrorHandling.new(failing).call(env)

      loop_record.reload
      expect(loop_record.status).to eq("failed")
      expect(loop_record.error_message).to include("key=[REDACTED]")
      expect(loop_record.error_message).not_to include("AIzaLEAK")
    end
  end
end

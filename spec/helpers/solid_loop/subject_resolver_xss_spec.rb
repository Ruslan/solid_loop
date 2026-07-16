require "rails_helper"

# Regression: sl_subject_link must not emit a
# dangerous href from the host-app subject_resolver — the resolver is the
# untrusted seam. javascript:/data:/protocol-relative URLs are dropped, leaving
# a plain-text label (no <a>). Safe relative + http(s) URLs still link.
RSpec.describe SolidLoop::ApplicationHelper, type: :helper do
  around do |ex|
    prev = SolidLoop.subject_resolver
    ex.run
    SolidLoop.subject_resolver = prev
  end

  def html_for(url)
    SolidLoop.subject_resolver = ->(_l) { url }
    loop = build(:solid_loop_loop, subject_type: "User", subject_id: 2)
    helper.sl_subject_link(loop).to_s
  end

  it "drops a javascript: URL and renders plain text" do
    html = html_for("javascript:alert(document.cookie)")
    expect(html).not_to include("javascript:")
    expect(html).not_to include("<a")
    expect(html).to eq("User #2")
  end

  it "drops a data: URL" do
    expect(html_for("data:text/html,<script>alert(1)</script>")).not_to include("<a")
  end

  it "drops a protocol-relative //host URL" do
    expect(html_for("//evil.example.com")).not_to include("<a")
  end

  it "still links safe relative and http(s) URLs" do
    expect(html_for("/users/2")).to include('href="/users/2"')
    expect(html_for("https://app.example.com/users/2")).to include('href="https://app.example.com/users/2"')
  end
end

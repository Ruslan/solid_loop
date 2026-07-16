# A deliberately-broken agent for the reconciliation-wrapper spec:
# `llm_provider` raises, simulating a renamed/missing method or a bug that
# escapes the ErrorHandling middleware's graceful allowlist. The claim path
# tolerates it (llm_lease_duration rescues and falls back to the default
# read_timeout), so the loop is genuinely claimed `running` — then the pipeline
# re-invokes llm_provider unguarded and the job-level rescue reconciles the loop
# to `failed` VISIBLY instead of stranding it `running`.
class LeaseBrokenAgent < LeaseTestAgent
  def llm_provider
    raise NoMethodError, "undefined method `foo' for a renamed agent"
  end
end

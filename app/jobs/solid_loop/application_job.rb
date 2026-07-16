module SolidLoop
  class ApplicationJob < ActiveJob::Base
    # SolidLoop requires a same-database transactional job backend (Solid
    # Queue / GoodJob in the app database). Successor jobs are enqueued INSIDE
    # the transaction that advances loop state, so state + dispatch commit
    # atomically — a crash or rollback leaves neither. The enqueue must
    # therefore not be deferred to after-commit. (Rails 7.1 has no such
    # deferral; the attribute exists from 7.2.)
    if respond_to?(:enqueue_after_transaction_commit=)
      self.enqueue_after_transaction_commit = false
    end
  end
end

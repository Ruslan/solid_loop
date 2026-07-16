module SolidLoop
  class LoopsController < ApplicationController
    before_action :set_loop, only: %i[show observe freeze unfreeze force_stop]

    def index
      query = SolidLoop::Admin::LoopsQuery.new(params)
      return redirect_to(loop_path(query.exact_match)) if query.exact_match

      @pagination = paginate(query.call)
      @loops = @pagination[:records]
    end

    def show
      messages_scope = SolidLoop::Admin::MessagesQuery
        .new(params, scope: @loop.messages.includes(:tool_calls).order(Arel.sql("COALESCE(conversation_order, id)")))
        .call

      @messages_pagination = paginate(messages_scope, per_page: 100)
      @messages = @messages_pagination[:records]
    end

    def observe
      @loop.update!(observe_enabled: !@loop.observe_enabled)
      redirect_to loop_path(@loop), notice: "Observe mode toggled."
    end

    def freeze
      @loop.with_lock do
        attributes = { frozen_at: Time.current }
        if SolidLoop::Loop::ACTIVE_STATUSES.include?(@loop.status)
          # Cleanup 4 + 6 — freezing an active loop pauses it: clear the LLM lease
          # (non-`running` target must NULL lease_expires_at so the DB CHECK holds
          # and the reaper stops re-selecting it) and synchronously fail+hide any
          # orphaned `processing` assistant shell so no paused loop keeps one.
          attributes.merge!(status: :paused, execution_token: nil, lease_expires_at: nil)
          fail_and_hide_processing_shells!(@loop)
        end
        @loop.update!(attributes)
      end
      redirect_to loop_path(@loop), notice: "Loop frozen."
    end

    def unfreeze
      @loop.update!(frozen_at: nil)
      redirect_to loop_path(@loop), notice: "Loop unfrozen."
    end

    def force_stop
      # Cleanup 6 — force-stop synchronously fails+hides the loop's processing
      # shell(s) inside the same transition txn, so no terminal loop retains an
      # orphaned hidden `processing` shell. The block runs under the loop lock.
      @loop.transition_status(
        from: SolidLoop::Loop::STOPPABLE_STATUSES,
        to: :failed,
        error_message: "Stopped by admin UI",
        execution_token: nil,
        lease_expires_at: nil
      ) { fail_and_hide_processing_shells!(@loop) }
      redirect_to loop_path(@loop), alert: "Loop force stopped."
    end

    private

    # Fail + hide any `processing` assistant/streaming shell for the loop
    # (born-hidden shell protocol): partial content is kept for audit but never
    # shown as canonical history. Mirrors Reaper#fail_and_hide_processing_shells!.
    def fail_and_hide_processing_shells!(loop)
      loop.messages.where(role: "assistant", status: "processing").find_each do |shell|
        shell.update!(status: "failed", is_hidden: true)
      end
    end

    def set_loop
      @loop = SolidLoop::Loop.find(params[:id])
    end
  end
end

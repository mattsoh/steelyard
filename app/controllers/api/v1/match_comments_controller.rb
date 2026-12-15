module Api
  module V1
    # Commenting on HCB when a match is made (see MatchComments): whether it's
    # on for the organization, the backfill of matches made before it was, the
    # list for HCB engineering, and the check for what's been uploaded from it.
    # The same controls as the matcher's header, with the same roles.
    class MatchCommentsController < BaseController
      def show
        render json: operations.match_comments(params[:organization_id])
      end

      def update
        render json: operations.set_match_comments(params[:organization_id], enabled: params[:enabled])
      end

      def backfill
        render json: operations.backfill_match_comments(params[:organization_id], mode: params[:mode], confirm: params[:confirm])
      end

      def export
        render json: operations.export_match_comments(params[:organization_id], all: params[:all])
      end

      def uploaded
        render json: operations.record_uploaded_match_comments(params[:organization_id], text: params[:text])
      end

      def verify
        render json: operations.verify_match_comments(params[:organization_id])
      end
    end
  end
end

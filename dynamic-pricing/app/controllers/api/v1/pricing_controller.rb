class Api::V1::PricingController < ApplicationController
  # One source of truth for the valid catalog: the same lists that drive
  # what RateRefreshService fetches. Extending the catalog (say, a fourth
  # hotel) is one edit there, and validation here follows automatically.
  VALID_PERIODS = RateRefreshService::PERIODS
  VALID_HOTELS = RateRefreshService::HOTELS
  VALID_ROOMS = RateRefreshService::ROOMS

  before_action :validate_params

  # Which HTTP status each refresh failure deserves. Everything here is an
  # upstream or server-side problem — never the client's fault, so never 400:
  #   504 the pricing model timed out on us
  #   503 fresh rates are knowingly unavailable for a while (allowance spent,
  #       or lookups paused after repeated failures)
  #   502 the pricing model failed, was unreachable, or answered nonsense
  ERROR_STATUSES = {
    RateApiClient::TimeoutError => :gateway_timeout,
    RateApiClient::QuotaExhaustedError => :service_unavailable,
    RateRefreshService::IncompleteResponseError => :service_unavailable,
    RateRefreshService::OnHoldError => :service_unavailable
  }.freeze

  def index
    period = params[:period]
    hotel  = params[:hotel]
    room   = params[:room]

    service = Api::V1::PricingService.new(period:, hotel:, room:)
    service.run
    if service.valid?
      render json: { rate: service.result, fetched_at: service.fetched_at.utc.iso8601 }
    else
      set_retry_after(service.refresh_error)
      render json: { error: service.errors.join(', ') },
             status: error_status(service.refresh_error)
    end
  end

  private

  def error_status(error)
    # No error object means the refresh itself worked but this combination
    # wasn't in the response — a fresh rate is knowingly unavailable: 503.
    return :service_unavailable if error.nil?

    ERROR_STATUSES.fetch(error.class, :bad_gateway)
  end

  # When we know how long the pause lasts, say so in the standard header.
  def set_retry_after(error)
    return unless error.is_a?(RateRefreshService::OnHoldError)

    seconds = (error.retry_at - Time.current).ceil
    response.headers["Retry-After"] = seconds.to_s if seconds.positive?
  end

  def validate_params
    # Validate required parameters
    unless params[:period].present? && params[:hotel].present? && params[:room].present?
      return render json: { error: "Missing required parameters: period, hotel, room" }, status: :bad_request
    end

    # Validate parameter values
    unless VALID_PERIODS.include?(params[:period])
      return render json: { error: "Invalid period. Must be one of: #{VALID_PERIODS.join(', ')}" }, status: :bad_request
    end

    unless VALID_HOTELS.include?(params[:hotel])
      return render json: { error: "Invalid hotel. Must be one of: #{VALID_HOTELS.join(', ')}" }, status: :bad_request
    end

    unless VALID_ROOMS.include?(params[:room])
      return render json: { error: "Invalid room. Must be one of: #{VALID_ROOMS.join(', ')}" }, status: :bad_request
    end
  end
end

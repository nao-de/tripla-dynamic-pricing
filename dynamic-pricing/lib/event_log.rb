# Structured logging: one event per line as key=value pairs, so an operator
# (or a log system) can filter and count without parsing prose. Example:
#
#   event=rate_lookup period=Summer hotel=GitawayHotel room=BooleanTwin outcome=served_fresh
#   event=rate_api_call try=1 duration_ms=14 outcome=ok
#
# Values containing spaces are quoted. Never log secrets (the API token is
# configuration, not an event field).
module EventLog
  def self.info(event, **fields)
    Rails.logger.info(line(event, fields))
  end

  def self.warn(event, **fields)
    Rails.logger.warn(line(event, fields))
  end

  def self.line(event, fields)
    (["event=#{event}"] + fields.map { |key, value| "#{key}=#{quote(value)}" }).join(" ")
  end

  def self.quote(value)
    text = value.to_s
    text.match?(/\s/) ? text.inspect : text
  end
end

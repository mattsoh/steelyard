# AppSignal Ruby gem configuration
# Visit our documentation for a list of all available configuration options.
# https://docs.appsignal.com/ruby/configuration/options.html
Appsignal.configure do |config|
  config.activate_if_environment("development", "production")
  config.name = "Steelyard"
  # The application's Push API key
  config.push_api_key = ENV["APPSIGNAL_PUSH_API_KEY"]

  # The session is not AppSignal's to see. It carries the flash, and the flash
  # is how a newly minted API token reaches the page that shows it once (see
  # ApiTokensController#create) -- so a sampled request would ship the
  # plaintext token off to a third party. Nothing in a session here is needed
  # to debug a trace; the user is identifiable from the request id in the logs.
  config.send_session_data = false

  # Configure actions that should not be monitored by AppSignal.
  # For more information see our docs:
  # https://docs.appsignal.com/ruby/configuration/ignore-actions.html
  # config.ignore_actions << "ApplicationController#isup"

  # Configure errors that should not be recorded by AppSignal.
  # For more information see our docs:
  # https://docs.appsignal.com/ruby/configuration/ignore-errors.html
  # config.ignore_errors << "MyCustomError"
end

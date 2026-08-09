# syntax = docker/dockerfile:1

# Make sure RUBY_VERSION matches the Ruby version in .ruby-version and Gemfile
ARG RUBY_VERSION=3.2.6
FROM ruby:$RUBY_VERSION-alpine

# Rails app lives here
WORKDIR /rails

# Set development environment
ENV RAILS_ENV="development" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT=""

# Install packages needed for development
RUN apk add --no-cache \
    build-base \
    git \
    pkgconfig \
    curl \
    sqlite-dev \
    sqlite \
    tzdata

# Install application gems
COPY Gemfile Gemfile.lock /rails/
RUN bundle install --gemfile=/rails/Gemfile

# Start the server by default, this can be overwritten at runtime
EXPOSE 3000
# Rails writes tmp/pids/server.pid on boot as an "a server is running" marker
# and deletes it on clean shutdown. If the container is killed abruptly, the
# file survives (the project folder is volume-mounted from the host), and the
# next boot refuses to start: "A server is already running. Exiting." Deleting
# it at startup is always safe: this container runs exactly one server, so any
# pid file present at boot is a stale leftover, never a live server.
CMD ["sh", "-c", "rm -f tmp/pids/server.pid && ./bin/rails db:prepare && ./bin/rails server -b 0.0.0.0"]

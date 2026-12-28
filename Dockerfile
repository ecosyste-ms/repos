FROM ruby:4.1.0-alpine

ENV APP_ROOT=/usr/src/app
ENV DATABASE_PORT=5432
WORKDIR $APP_ROOT

# * Setup system
# * Install Ruby dependencies
RUN apk add --update \
    build-base \
    netcat-openbsd \
    git \
    nodejs \
    postgresql-dev \
    tzdata \
    curl-dev \
    bash \
    libc6-compat \
    yaml-dev \
    libffi-dev \
    jemalloc \
 && rm -rf /var/cache/apk/*

ENV LD_PRELOAD=/usr/lib/libjemalloc.so.2
ENV RUBY_YJIT_ENABLE=1 

# Will invalidate cache as soon as the Gemfile changes
COPY Gemfile Gemfile.lock $APP_ROOT/

RUN apk add --no-cache --virtual .commonmarker-build cargo clang-dev \
 && bundle config set --global frozen 1 \
 && bundle config set without 'development test' \
 && CARGO_HOME=/tmp/cargo bundle install --jobs 2 \
 && rm -rf /tmp/cargo \
 && apk del .commonmarker-build

# ========================================================
# Application layer

# Copy application code
COPY . $APP_ROOT

RUN bundle exec bootsnap precompile --gemfile app/ lib/

# Precompile assets for a production environment.
# This is done to include assets in production images on Dockerhub.
RUN RAILS_ENV=production bundle exec rake assets:precompile

RUN adduser -D app \
 && chmod -R a+rX "$(bundle show gitlab-faraday)/lib" \
 && mkdir -p tmp/pids log data public/sitemap \
 && chown -R app tmp log db/schema.rb data public/sitemap openapi/api/v1/openapi.yaml \
 && ln -s data/redis.json redis.json \
 && ln -s data/github_tokens.json github_tokens.json \
 && ln -s "$APP_ROOT/log/github_synchro_error.log" /var/log/github_synchro_error.log
USER app

# Startup
CMD ["bin/docker-start"]

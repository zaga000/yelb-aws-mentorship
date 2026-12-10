FROM ruby:3.3

WORKDIR /app

COPY *.rb ./
COPY Gemfile Gemfile
COPY modules modules

ENV LANG=en_us.UTF-8
ENV LC_ALL=C.UTF-8
ENV RACK_ENV=production

RUN gem install sinatra --no-document && \
    gem install redis -v 4.8.1 --no-document && \
    gem install pg -v 1.5.9 --no-document && \
    gem install aws-sdk-dynamodb --no-document && \
    gem install rackup:2.2.1 puma:6.6.1 --no-document && \
    gem install opentelemetry-sdk opentelemetry-exporter-otlp \
        opentelemetry-instrumentation-sinatra \
        opentelemetry-instrumentation-pg \
        opentelemetry-instrumentation-redis --no-document

WORKDIR /
ADD startup.sh startup.sh

CMD ["./startup.sh"]
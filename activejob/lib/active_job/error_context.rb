# frozen_string_literal: true

module ActiveJob
  module ErrorContext # :nodoc:
    class JobAttachment # :nodoc:
      attr_reader :job

      def initialize(job)
        @job = job
      end

      def marshal_dump
        return unless @job&.class&.name

        @job.serialize
      rescue SerializationError
        nil
      end

      def marshal_load(data)
        @job = data ? ActiveJob::Base.deserialize(data) : nil
      rescue UnknownJobClassError, DeserializationError
        @job = nil
      end
    end

    def self.attach(error, job)
      return if error.frozen? || error.instance_variable_defined?(:@__active_job)

      error.instance_variable_set(:@__active_job, JobAttachment.new(job))
    end

    def self.call(error, context:, **)
      return context unless context[:job].nil?

      while error
        if job = error.instance_variable_get(:@__active_job)&.job
          context[:job] = job
          break
        end
        error = error.cause
      end

      context
    end
  end
end

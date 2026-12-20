# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/hash/reverse_merge"
require "active_support/core_ext/string/filters"
require "active_support/core_ext/symbol/starts_ends_with"

module ActiveModel
  module SchematizedJson
    extend ActiveSupport::Concern

    included do
      class_attribute :schematized_json_attributes, instance_accessor: false, default: [].freeze # :nodoc:
      class_attribute :_delegated_json_types, instance_accessor: false, default: {}.freeze # :nodoc:
    end

    module ClassMethods
      # Provides a schema-enforced access object for a JSON attribute. This allows you to assign values
      # directly from the UI as strings, and still have them set with the correct JSON type in the database.
      #
      # Only the three basic JSON types are supported: boolean, integer, and string. No nesting either.
      # These types can either be set by referring to them by their symbol or by setting a default value.
      # Anything else raises an ArgumentError when the schema is declared.
      # Default values are filled in when the attribute is loaded or assigned.
      #
      # Examples:
      #
      # ```
      # class Account < ApplicationRecord
      #   has_json :settings, restrict_creation_to_admins: true, max_invites: 10, greeting: "Hello!"
      #   has_json :flags, beta: false, staff: :boolean
      # end
      #
      # a = Account.new
      # a.settings.restrict_creation_to_admins? # => true
      # a.settings.max_invites = "100" # => Set to integer 100
      # a.settings = { "restrict_creation_to_admins" => "false", "max_invites" => "500", "greeting" => "goodbye" }
      # a.settings.greeting # => "goodbye"
      # a.flags.staff # => nil
      # a.flags.staff? # => false
      # a.flags.to_h # => { "beta" => false, "staff" => nil }
      # ```
      def has_json(attr, **schema)
        types = schema.to_h { |key, declaration| [ key.to_s, SchematizedJson.type_for(declaration) ] }

        define_json_attribute(attr, schema) { types }
      end

      # Like `has_json` but each schema key also becomes its own set of accessor methods.
      #
      # Each key uses the schema's type, so `normalizes` applies to it however
      # the key is assigned.
      #
      # ```
      # class Account < ApplicationRecord
      #   has_delegated_json :flags, beta: false, staff: :boolean, nickname: :string
      #   normalizes :nickname, with: -> nickname { nickname.strip }
      # end
      #
      # a = Account.new
      # a.beta? # => false
      # a.beta = true
      # a.beta # => true
      # a.flags = { nickname: " Bob " }
      # a.nickname # => "Bob"
      # ```
      def has_delegated_json(attr, **schema)
        types = schema.to_h { |key, declaration| [ key.to_s, SchematizedJson.type_for(declaration) ] }
        keys = types.keys

        # Decorations declared before the key, like normalizes, move to the key's type and leave no attribute slot.
        types, decorated_keys = decorate_with_earlier_attribute_decorations(types)
        discard_attribute_slots(decorated_keys)
        self._delegated_json_types = ActiveSupport::Ractors.try_make_shareable(own_delegated_json_types.merge(types).freeze)

        # Looked up on read to pick up decorations declared later, like normalizes.
        define_json_attribute(attr, schema) { keys.index_with { |key| self.class.delegated_json_type(key) } }

        keys.each do |key|
          define_method(key)       { public_send(attr).public_send(key) }
          define_method("#{key}?") { public_send(attr).public_send("#{key}?") }
          define_method("#{key}=") { |value| public_send(attr).public_send("#{key}=", value) }
        end
      end

      # The type of a delegated key. A subclass answers its own declaration, else its parent's current one, so a
      # decoration the parent declares later reaches the subclass.
      def delegated_json_type(key) # :nodoc:
        key = key.to_s
        klass = self
        while klass.respond_to?(:_delegated_json_types)
          types = klass._delegated_json_types
          return types[key] if klass.own_delegated_json_types.equal?(types) && types.key?(key)
          klass = klass.superclass
        end
      end

      def own_delegated_json_types # :nodoc:
        parent = superclass
        types = _delegated_json_types
        parent.respond_to?(:_delegated_json_types) && parent._delegated_json_types.equal?(types) ? {}.freeze : types
      end

      def decorate_delegated_json_types(names, &decorator) # :nodoc:
        delegated, remaining = names.partition { |name| delegated_json_type(name) }
        return names if delegated.empty?

        updated = own_delegated_json_types.dup
        delegated.each do |name|
          key = name.to_s
          type = decorator.call(key, updated[key] || delegated_json_type(key))
          updated[key] = type if type
        end
        self._delegated_json_types = ActiveSupport::Ractors.try_make_shareable(updated.freeze)
        remaining
      end

      private
        def pending_attribute_modification_chain
          chain = []
          klass = self
          while klass.respond_to?(:pending_attribute_modifications, true)
            chain.unshift(klass)
            klass = klass.superclass
          end
          chain.flat_map { |k| k.send(:pending_attribute_modifications) }
        end

        def decorate_with_earlier_attribute_decorations(types)
          decorators = pending_attribute_modification_chain.select do |modification|
            modification.respond_to?(:decorator) && modification.names && !modification.outermost
          end

          decorated_keys = []
          decorated = types.to_h do |key, type|
            decorators.each do |modification|
              next unless modification.names.any? { |name| name.to_s == key }
              decorated_keys << key
              type = modification.decorator.call(key, type) || type
            end
            [ key, type ]
          end

          [ decorated, decorated_keys.uniq ]
        end

        # Drops the slots that earlier decorations created for the keys. Keys declared with `attribute` or backed by columns keep their slots.
        def discard_attribute_slots(keys)
          return if keys.empty?

          declared = pending_attribute_modification_chain.filter_map do |modification|
            modification.name.to_s if modification.respond_to?(:name)
          end
          to_discard = keys - declared
          return if to_discard.empty?

          add_pending_attribute_modification(DiscardSlots.new(to_discard))
          reset_default_attributes
        end

        def define_json_attribute(attr, schema, &types)
          attr_name = attr.to_s
          # Types declared by symbol have no default, so they're nulled out.
          defaults = schema.to_h { |key, declaration| [ key.to_s, (declaration unless declaration.is_a?(Symbol)) ] }

          decorate_attributes([attr]) do |_name, cast_type|
            ActiveModel::SchematizedJson::SchemaDefaultsType.new(cast_type, defaults)
          end

          define_method(attr) do
            # Plain Active Model attributes without a default start as nil and skip casting, so load them as if
            # nothing was stored to pick up the defaults without counting as a change.
            @attributes.write_from_database(attr_name, nil) if attribute(attr_name).nil?

            # No memoization used in order to stay compatible with #reload (and because it's such a thin accessor).
            ActiveModel::SchematizedJson::DataAccessor.new(instance_exec(&types), data: attribute(attr_name))
          end

          define_method("#{attr}=") do |data|
            if data.nil?
              # Reset the attribute to the schema defaults.
              _write_attribute(attr_name, nil)
            else
              public_send(attr).assign_data_with_type_casting(data)
            end
          end

          ActiveSupport::ClassAttribute.update(self, :schematized_json_attributes) do |attributes|
            (attributes | [attr_name]).freeze
          end
        end
    end

    # :nodoc:
    DiscardSlots = Struct.new(:names) do
      def apply_to(attributes)
        names.each do |name|
          attributes.delete(name) unless attributes[name]&.from_database?
        end
      end
    end

    # Types are declared by symbol, like :boolean, or by a default value of that type, like true.
    def self.type_for(declaration) # :nodoc:
      case declaration
      when :boolean, :integer, :string
        ActiveModel::Type.lookup declaration
      when true, false
        ActiveModel::Type.lookup :boolean
      when Integer
        ActiveModel::Type.lookup :integer
      when String
        ActiveModel::Type.lookup :string
      when Hash
        raise ArgumentError, "Nested objects are not supported in JSON schemas"
      else
        raise ArgumentError, "Only boolean, integer, or strings are allowed as JSON schema types"
      end
    end

    # :nodoc:
    class DataAccessor
      include ActiveModel::ForbiddenAttributesProtection

      def initialize(types, data:)
        @types, @data = types, data
      end

      def assign_data_with_type_casting(new_data)
        sanitize_for_mass_assignment(new_data).each { |k, v| public_send "#{k}=", v }
      end

      def as_json(options = nil)
        @data.as_json(options)
      end

      def to_h
        @data.dup
      end

      private
        def method_missing(method_name, *args, **kwargs)
          key = method_name.name.remove(/[?=]\z/)

          if @types.key? key
            if method_name.ends_with?("?")
              @data[key].present?
            elsif method_name.ends_with?("=")
              @data[key] = @types[key].cast(args.first)
            else
              @data[key]
            end
          else
            super
          end
        end

        def respond_to_missing?(method_name, include_private = false)
          @types.key?(method_name.name.remove(/[?=]\z/)) || super
        end
    end

    # :nodoc:
    class SchemaDefaultsType < ActiveSupport::Delegation::DelegateClass(ActiveModel::Type::Value)
      def initialize(cast_type, defaults)
        super(cast_type)
        @defaults = defaults
      end

      def cast(value)
        with_defaults(super)
      end

      def deserialize(value)
        with_defaults(super)
      end

      # Defaults alone never count as a change, so compare against the stored value with defaults applied.
      def changed_in_place?(raw_old_value, new_value)
        deserialize(raw_old_value) != new_value
      end

      private
        # Anything other than an object, like legacy data or a serialized string, is left alone.
        def with_defaults(value)
          case value
          when nil  then @defaults.transform_values(&:dup)
          when Hash then value.reverse_merge(@defaults.transform_values(&:dup))
          else value
          end
        end
    end

    private
      def attribute_names_to_always_insert
        # Defaults alone are not a change, so the has_json attributes are always inserted to persist them.
        self.class.schematized_json_attributes
      end
  end
end

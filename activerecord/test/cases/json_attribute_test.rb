# frozen_string_literal: true

require "cases/helper"
require "cases/json_shared_test_cases"

class JsonAttributeTest < ActiveRecord::TestCase
  include JSONSharedTestCases
  self.use_transactional_tests = false

  class JsonDataTypeOnText < ActiveRecord::Base
    self.table_name = "json_data_type"

    attribute :payload,  :json
    attribute :settings, :json

    store_accessor :settings, :resolution
  end

  class JsonDataTypeWithSchema < ActiveRecord::Base
    self.table_name = "json_data_type"

    attribute :settings, :json

    has_json :settings, max_invites: 10, beta: :boolean
  end

  class JsonDataTypeWithDelegatedSchema < ActiveRecord::Base
    self.table_name = "json_data_type"

    attribute :settings, :json

    has_delegated_json :settings, nickname: :string
    normalizes :nickname, with: -> nickname { nickname.strip }
  end

  def setup
    super
    @connection.drop_table("json_data_type", if_exists: true)
    main_ractor_connection(@connection).create_table("json_data_type") do |t|
      t.string "payload"
      t.string "settings"
    end
  end

  def test_invalid_json_can_be_updated
    model = klass.create!
    @connection.execute("UPDATE #{klass.table_name} SET payload = '---'")

    model.reload
    assert_equal "---", model.payload_before_type_cast
    assert_error_reported(JSON::ParserError) do
      assert_nil model.payload
    end

    model.update(payload: "no longer invalid")
    assert_equal("no longer invalid", model.payload)
  end

  def test_has_json_read_of_null_column_is_not_a_change
    model = JsonDataTypeWithSchema.create!
    @connection.execute("UPDATE #{JsonDataTypeWithSchema.table_name} SET settings = NULL WHERE id = #{model.id}")
    model.reload

    assert_equal 10, model.settings.max_invites
    assert_not model.settings.beta?
    assert_not_predicate model, :changed?
  end

  def test_has_json_read_of_empty_object_is_not_a_change
    model = JsonDataTypeWithSchema.create!
    @connection.execute("UPDATE #{JsonDataTypeWithSchema.table_name} SET settings = '{}' WHERE id = #{model.id}")
    model.reload

    assert_equal 10, model.settings.max_invites
    assert_not_predicate model, :changed?
  end

  def test_has_json_read_on_new_record_is_not_a_change
    model = JsonDataTypeWithSchema.new
    model.settings.max_invites

    assert_not_predicate model, :changed?
  end

  def test_has_json_writes_mark_record_as_changed
    model = JsonDataTypeWithSchema.create!
    model.settings.beta = "1"

    assert_predicate model, :settings_changed?
    assert_equal true, model.settings.beta
  end

  def test_has_json_persists_defaults_on_insert
    [true, false].each do |partial_inserts|
      JsonDataTypeWithSchema.with(partial_inserts: partial_inserts) do
        model = JsonDataTypeWithSchema.create!
        stored = @connection.select_value("SELECT settings FROM #{JsonDataTypeWithSchema.table_name} WHERE id = #{model.id}")

        assert_equal({ "max_invites" => 10, "beta" => nil }, JSON.parse(stored || "null"), "with partial_inserts = #{partial_inserts}")
        assert_not model.saved_change_to_settings?, "with partial_inserts = #{partial_inserts}"
      end
    end
  end

  def test_has_delegated_json_persists_normalized_values
    model = JsonDataTypeWithDelegatedSchema.create!(nickname: "  Bob  ")
    stored = @connection.select_value("SELECT settings FROM #{JsonDataTypeWithDelegatedSchema.table_name} WHERE id = #{model.id}")

    assert_equal({ "nickname" => "Bob" }, JSON.parse(stored))
    assert_equal "Bob", model.reload.nickname
  end

  def test_has_delegated_json_normalized_assignment_of_same_value_is_not_a_change
    model = JsonDataTypeWithDelegatedSchema.create!(nickname: "Bob")

    model.nickname = "  Bob  "
    assert_not_predicate model, :changed?

    model.nickname = "  Alice  "
    assert_equal({ "settings" => [{ "nickname" => "Bob" }, { "nickname" => "Alice" }] }, model.changes)
  end

  def test_has_delegated_json_keys_stay_out_of_the_attributes
    model = JsonDataTypeWithDelegatedSchema.create!(nickname: "Bob")

    assert_not_includes model.attributes, "nickname"
    assert_not_includes model.attributes_before_type_cast, "nickname"
    assert_not_includes JsonDataTypeWithDelegatedSchema.attribute_names, "nickname"
    assert_not JsonDataTypeWithDelegatedSchema.has_attribute?(:nickname)
    assert_not model.has_attribute?(:nickname)
    assert_not_respond_to model, :nickname_changed?
    assert_not_includes JsonDataTypeWithDelegatedSchema.inspect, "nickname:"
    assert_not_includes model.inspect, "nickname: nil"
    assert_equal "Bob", JsonDataTypeWithDelegatedSchema.new(model.attributes.except("id")).nickname
  end

  def test_has_delegated_json_type_key_does_not_activate_sti
    klass = Class.new(ActiveRecord::Base) do
      self.table_name = "json_data_type"
      attribute :settings, :json
      has_delegated_json :settings, type: :string
    end

    model = klass.create!(type: "custom")
    assert_equal "custom", model.reload.type
  end

  def test_has_delegated_json_updated_at_key_does_not_break_cache_version
    klass = Class.new(ActiveRecord::Base) do
      def self.name
        "JsonDataType"
      end

      self.table_name = "json_data_type"
      self.cache_versioning = true
      attribute :settings, :json
      has_delegated_json :settings, updated_at: :string
    end

    model = klass.create!(updated_at: "2026-01-01")
    assert_nil model.cache_version
    assert_equal "json_data_types/#{model.id}", model.cache_key_with_version
  end

  def test_has_json_leaves_non_object_json_alone
    model = JsonDataTypeWithSchema.create!
    @connection.execute("UPDATE #{JsonDataTypeWithSchema.table_name} SET settings = '[1, 2]' WHERE id = #{model.id}")
    model.reload

    assert_equal [1, 2], model[:settings]
    assert_not_predicate model, :changed?
  end

  def test_has_delegated_json_after_normalizes_leaves_no_attribute_slot
    klass = Class.new(ActiveRecord::Base) do
      def self.name
        "JsonDataType"
      end

      self.table_name = "json_data_type"
      attribute :settings, :json
      normalizes :nickname, with: -> nickname { nickname.strip }
      has_delegated_json :settings, nickname: :string
    end

    assert_not_includes klass.attribute_names, "nickname"

    model = klass.create!(nickname: "  Bob  ")
    assert_equal "Bob", model.nickname
    assert_not_includes model.attributes.keys, "nickname"
    assert_equal "Bob", klass.find(model.id).nickname
  end

  def test_has_delegated_json_preserves_existing_database_column
    klass = Class.new(ActiveRecord::Base) do
      self.table_name = "json_data_type"
      attribute :settings, :json
      normalizes :payload, with: -> payload { payload.strip }
      has_delegated_json :settings, payload: :string
    end

    assert_includes klass.attribute_names, "payload"
    assert klass.has_attribute?(:payload)

    model = klass.create!(payload: "  from_json  ")
    assert_equal "from_json", model.payload
    model.write_attribute(:payload, "  from_column  ")
    model.save!
    assert_equal "from_column", klass.find(model.id).read_attribute(:payload)
  end

  private
    def column_type
      :string
    end

    def klass
      JsonDataTypeOnText
    end
end

# frozen_string_literal: true

require 'rails_helper'
require 'zip'

RSpec.describe 'Users::ImportData archive directory isolation', type: :service do
  let(:victim) { create(:user, email: 'alice+audit@example.com') }
  let(:attacker) { create(:user, email: 'alice_audit@example.com') }
  let(:timestamp) { Time.zone.parse('2026-12-10 12:00:00') }
  let(:victim_archive) { Rails.root.join('tmp', "victim-#{SecureRandom.hex(6)}.zip") }
  let(:attacker_archive) { Rails.root.join('tmp', "attacker-#{SecureRandom.hex(6)}.zip") }
  let(:captured_places) { [] }

  def write_zip(path, entries)
    Zip::OutputStream.open(path.to_s) do |zip|
      entries.each do |name, content|
        zip.put_next_entry(name)
        zip.write(content)
      end
    end
  end

  before do
    allow(Time).to receive(:current).and_return(timestamp)
    allow(Revisions::ImportTransaction).to receive(:call) do |*_args, &block|
      block.call
    end
    notification = instance_double(Notifications::Create, call: true)
    allow(Notifications::Create).to receive(:new).and_return(notification)
    allow(Users::ImportData::Places).to receive(:new) do |user, records|
      expect(user).to eq(attacker)
      captured_places.concat(records)
      instance_double(Users::ImportData::Places, call: records.size)
    end
  end

  after do
    FileUtils.rm_f(victim_archive)
    FileUtils.rm_f(attacker_archive)
    sanitized = victim.email.gsub(/[^0-9A-Za-z._-]/, '_')
    FileUtils.rm_rf(Rails.root.join('tmp', "import_#{sanitized}_#{timestamp.to_i}"))
  end

  it 'reuses extracted files from another account when sanitized email and second collide' do
    victim_name = 'VICTIM_PRIVATE_LOCATION_MARKER'
    write_zip(victim_archive, {
      'manifest.json' => '{"format_version":2,"files":{}}',
      'places.jsonl' => { name: victim_name, latitude: 12.9716, longitude: 77.5946 }.to_json + "\n"
    })
    write_zip(attacker_archive, {
      'manifest.json' => '{"format_version":2,"files":{}}'
    })

    victim_service = Users::ImportData.new(victim, victim_archive)
    attacker_service = Users::ImportData.new(attacker, attacker_archive)

    # Exercise the real import entry point so each service computes its own
    # temporary directory using the production path construction.
    allow(victim_service).to receive(:filter_restored_anomalies)
    allow(victim_service).to receive(:cleanup_temporary_files)
    allow(victim_service).to receive(:process_archive_data)

    allow(attacker_service).to receive(:filter_restored_anomalies)
    allow(attacker_service).to receive(:cleanup_temporary_files)
    allow(attacker_service).to receive(:process_archive_data) do
      directory = attacker_service.instance_variable_get(:@import_directory)
      handler = Users::ImportData::V2Handler.new(attacker, directory, { places_created: 0 })
      handler.send(:import_places)
    end

    victim_service.import
    attacker_service.import

    expect(victim.email).not_to eq(attacker.email)
    expect(victim.email.gsub(/[^0-9A-Za-z._-]/, '_')).to eq(
      attacker.email.gsub(/[^0-9A-Za-z._-]/, '_')
    )
    expect(captured_places).to include(
      hash_including('name' => victim_name, 'latitude' => 12.9716, 'longitude' => 77.5946)
    )
  end
end

#!/usr/bin/env ruby
# Read a release notes Markdown body from stdin and validate the metadata used
# by aethernative-site. Return 1 for missing/invalid fields; CI treats it as a
# warning so the existing download synchronization can continue.
require 'yaml'

def bilingual_errors(value, path)
  %w[zh en].map do |lang|
    text = value.is_a?(Hash) ? value[lang] : nil
    "#{path}.#{lang}" unless text.is_a?(String) && !text.strip.empty?
  end.compact
end

# Match the same hidden comment syntax as scripts/lib/release-sync.mjs.
block = STDIN.read.match(/<!--\s*aethernative\s*\r?\n(.*?)-->/m)
unless block
  puts 'Missing <!-- aethernative --> metadata block'
  exit 1
end

begin
  data = YAML.safe_load(block[1])
rescue Psych::Exception, ArgumentError
  puts 'Invalid YAML in aethernative metadata'
  exit 1
end
unless data.is_a?(Hash)
  puts 'Expected a YAML mapping in aethernative metadata'
  exit 1
end

errors = bilingual_errors(data['summary'], 'summary')
notes = data['notes']
if !notes.is_a?(Array) || notes.empty?
  errors << 'notes (nonempty list required)'
else
  notes.each_with_index do |note, i|
    path = "notes[#{i}]"
    unless note.is_a?(Hash)
      errors << path
      next
    end
    errors.concat(bilingual_errors(note['title'], "#{path}.title"))
    items = note['items']
    if !items.is_a?(Array) || items.empty?
      errors << "#{path}.items (nonempty list required)"
    else
      items.each_with_index do |item, j|
        errors.concat(bilingual_errors(item, "#{path}.items[#{j}]"))
      end
    end
  end
end

unless errors.empty?
  puts "Missing or invalid bilingual fields: #{errors.join(', ')}"
  exit 1
end
puts 'Bilingual website release notes are complete.'

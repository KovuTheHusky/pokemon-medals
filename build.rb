#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'mini_magick'
require 'net/http'
require 'nokogiri'
require 'set'
require 'tempfile'
require 'uri'

# --- CONFIGURATION ---
API_ENDPOINT = 'https://pokemongo.fandom.com/api.php'
USER_AGENT   = 'pokemon-medals-builder/2.0 (https://github.com/KovuTheHusky/pokemon-medals)'
ICON_SIZE    = 256
CONCURRENCY  = 8
MAX_RETRIES  = 3

TIERS = %i[shadow bronze silver gold platinum].freeze
OUTPUT_FOLDERS = %w[
  general/shadow general/bronze general/silver general/gold general/platinum
  type/shadow type/bronze type/silver type/gold type/platinum
  other
].freeze

# Optional local overrides for medals not yet available upstream:
# { "Event Display Name" => "manual_assets/file.webp" }
MANUAL_MEDALS = {}.freeze

# Display name normalizations to match in-game English naming
NAME_OVERRIDES = {
  'Fairy-Tale Girl' => 'Fairy Tale Girl'
}.freeze

# Small words kept lowercase when title-casing MediaWiki file titles
LOWERCASE_WORDS = %w[and of the in for on at to by].freeze

# --- HTTP HELPERS ---

def http_get(url, retries: MAX_RETRIES, redirect_limit: 5)
  raise "Too many redirects for #{url}" if redirect_limit <= 0

  uri = URI.parse(url)
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = (uri.scheme == 'https')
  http.open_timeout = 15
  http.read_timeout = 30

  request = Net::HTTP::Get.new(uri.request_uri)
  request['User-Agent'] = USER_AGENT
  request['Accept'] = '*/*'

  response = http.request(request)

  case response
  when Net::HTTPSuccess
    response.body
  when Net::HTTPRedirection
    location = response['location']
    next_url = URI.join(url, location).to_s
    http_get(next_url, retries: retries, redirect_limit: redirect_limit - 1)
  else
    raise "HTTP #{response.code} #{response.message} for #{url}"
  end
rescue StandardError => e
  raise e if retries <= 1

  sleep(0.5 * (MAX_RETRIES - retries + 2))
  http_get(url, retries: retries - 1, redirect_limit: redirect_limit)
end

def api_get(params)
  query = URI.encode_www_form(params.merge(format: 'json'))
  body = http_get("#{API_ENDPOINT}?#{query}")
  data = JSON.parse(body)
  raise "MediaWiki API error: #{data['error']}" if data['error']

  data
end

def fetch_parsed_page(page_title)
  data = api_get(action: 'parse', page: page_title, prop: 'text')
  html = data.dig('parse', 'text', '*')
  raise "Empty HTML returned for page #{page_title}" if html.nil? || html.empty?

  Nokogiri::HTML(html)
end

def fetch_category_files(category_title)
  files = []
  gcmcontinue = nil

  loop do
    params = {
      action: 'query',
      generator: 'categorymembers',
      gcmtitle: category_title,
      gcmnamespace: '6', # File namespace only
      gcmlimit: '50',
      prop: 'imageinfo',
      iiprop: 'url|size'
    }
    params[:gcmcontinue] = gcmcontinue if gcmcontinue

    data = api_get(params)
    pages = data.dig('query', 'pages') || {}
    pages.each_value do |page|
      info = page['imageinfo']&.first
      next unless info && info['url']

      files << {
        title: page['title'],
        url: normalize_wikia_url(info['url']),
        width: info['width'],
        height: info['height']
      }
    end

    gcmcontinue = data.dig('continue', 'gcmcontinue')
    break unless gcmcontinue
  end

  files
end

# --- TEXT & URL HELPERS ---

def normalize_text(text)
  text.to_s
      .gsub('*', '')
      .gsub(/[‘’]/, "'")
      .gsub(/[“”]/, '"')
      .gsub(/[–—]/, '-')
      .gsub("\u00A0", ' ')
      .gsub(/\s+/, ' ')
      .strip
end

def clean_filename(text)
  slug = normalize_text(text)
         .downcase
         .gsub('%c3%a9', 'e')
         .gsub('é', 'e')
         .gsub("'", '')
         .gsub('"', '')
         .gsub('.', '')
         .gsub(':', '')
         .gsub(/[^a-z0-9\-_]/, '-')
         .gsub(/-+/, '-')
         .sub(/^-/, '')
         .sub(/-$/, '')
  slug[0...100].sub(/-$/, '')
end

def normalize_wikia_url(url)
  return nil if url.nil? || url.empty? || url.start_with?('data:')

  url = "https:#{url}" if url.start_with?('//')
  # Strip Wikia thumbnail scaling and cache-buster query to fetch full-resolution original
  url.sub(%r{/revision/latest.*$}, '/revision/latest')
end

def extract_cell_image_url(cell)
  return nil unless cell

  link = cell.at_css('a.image, a.mw-file-description')
  if link && link['href'] && link['href'].include?('static.wikia.nocookie.net')
    return normalize_wikia_url(link['href'])
  end

  img = cell.at_css('img')
  return nil unless img

  raw = img['data-src'] || img['src']
  normalize_wikia_url(raw)
end

def file_title_to_display_name(file_title)
  base = file_title.sub(/^File:/i, '').sub(/\.\w+$/, '').sub(/\s+medal$/i, '').strip
  words = base.split(/\s+/)
  formatted = words.each_with_index.map do |word, idx|
    if idx.positive? && LOWERCASE_WORDS.include?(word.downcase)
      word.downcase
    elsif word == word.downcase && word.match?(/^[a-z]/)
      word.capitalize
    else
      word
    end
  end
  normalize_text(formatted.join(' '))
end

# --- IMAGE PROCESSING ---

def pure_white_shadow?(filepath)
  # Measure peak RGB brightness of opaque pixels (ignoring transparent background).
  # Official shadow icons use #efefef (~0.937); a few newer uploads on Fandom are pure #ffffff (1.0),
  # which are invisible on white backgrounds unless tinted to #efefef.
  max_rgb = MiniMagick.convert do |cmd|
    cmd << filepath
    cmd.background('black')
    cmd.alpha('remove')
    cmd.alpha('off')
    cmd.format('%[fx:maxima]')
    cmd << 'info:'
  end
  max_rgb.to_f >= 0.99
rescue StandardError
  false
end

def process_image_to_webp(source_path, dest_path, is_shadow: false)
  normalize_white = is_shadow && pure_white_shadow?(source_path)

  MiniMagick.convert do |cmd|
    cmd << source_path
    cmd.background('none')
    cmd.filter('Lanczos')
    cmd.resize("#{ICON_SIZE}x#{ICON_SIZE}")
    cmd.gravity('center')
    cmd.extent("#{ICON_SIZE}x#{ICON_SIZE}")
    if normalize_white
      # Scale RGB #ffffff -> #efefef (239/255 = 0.937255) while preserving smooth anti-aliased alpha
      cmd.channel('RGB')
      cmd.evaluate('Multiply', '0.937255')
      cmd << '+channel'
    end
    cmd.strip
    cmd.define('webp:method=6')
    cmd.quality('90')
    cmd << "webp:#{dest_path}"
  end
end

def download_and_convert(url, dest_path, is_shadow: false)
  bytes = http_get(url)
  raise "Downloaded empty response from #{url}" if bytes.nil? || bytes.empty?

  Tempfile.create(['medal_src_', '.img']) do |tmp|
    tmp.binmode
    tmp.write(bytes)
    tmp.flush
    process_image_to_webp(tmp.path, dest_path, is_shadow: is_shadow)
  end
end

# --- SCRAPING LOGIC ---

def collect_tiered_medals(doc)
  general = {}
  type = {}
  jobs = []

  doc.css('table.pogo-legacy-table').each do |table|
    # Skip the "not released, but are present in the game code" table
    prev = table.previous_element
    next if prev && prev.text.match?(/not released|unreleased/i)

    header_cells = table.css('tr').first&.css('th') || []
    headers = header_cells.map { |th| normalize_text(th.text).downcase }
    next unless headers.include?('bronze') && headers.include?('platinum')

    col_map = {
      name: headers.index('name') || 0,
      req: headers.index('requirement') || 1,
      shadow: headers.index('none') || 2,
      bronze: headers.index('bronze') || 3,
      silver: headers.index('silver') || 4,
      gold: headers.index('gold') || 5,
      platinum: headers.index('platinum') || 6
    }

    table.css('tr')[1..].to_a.each do |row|
      cols = row.css('td')
      next if cols.length < 7

      raw_name = normalize_text(cols[col_map[:name]].text)
      next if raw_name.empty?

      display_name = NAME_OVERRIDES.fetch(raw_name, raw_name)
      slug = clean_filename(display_name)
      req_text = normalize_text(cols[col_map[:req]].text).downcase
      is_type = req_text.end_with?('-type caught')

      tier_urls = {}
      TIERS.each do |tier|
        url = extract_cell_image_url(cols[col_map[tier]])
        tier_urls[tier] = url if url
      end
      next unless tier_urls.size == TIERS.size

      category = is_type ? :type : :general
      folder_base = is_type ? 'type' : 'general'
      (is_type ? type : general)[slug] = display_name

      tier_urls.each do |tier, url|
        jobs << {
          label: "[#{category.upcase}/#{tier}] #{display_name}",
          url: url,
          dest: "#{folder_base}/#{tier}/#{slug}.webp",
          is_shadow: tier == :shadow
        }
      end
    end
  end

  [general, type, jobs]
end

def collect_other_medals
  exclusive_files = fetch_category_files('Category:Exclusive medal assets')
  all_medal_files = fetch_category_files('Category:Medal assets')

  combined = {}
  (exclusive_files + all_medal_files).each do |file|
    title = file[:title]
    # Keep only standalone medal assets; exclude blank badge frames, Vivillon sub-medals,
    # and tiered general/type assets (* shadow/Bronze/Silver/Gold/Platinum.png).
    next unless title.match?(/\bmedal\.png$/i)
    next if title.match?(/^File:Badge Frame\b/i)
    next if title.match?(/^File:Vivillon\b/i)
    next if title.match?(/\b(shadow|bronze|silver|gold|platinum)\.png$/i)

    combined[title] ||= file
  end

  other = {}
  jobs = []

  combined.keys.sort.each do |title|
    file = combined[title]
    display_name = file_title_to_display_name(title)
    slug = clean_filename(display_name)
    next if slug.empty?

    other[slug] = display_name
    jobs << {
      label: "[OTHER] #{display_name}",
      url: file[:url],
      dest: "other/#{slug}.webp",
      is_shadow: false
    }
  end

  [other, jobs]
end

def run_download_jobs(jobs)
  queue = Queue.new
  jobs.each { |j| queue << j }

  mutex = Mutex.new
  failures = []
  completed = 0
  total = jobs.size

  workers = Array.new([CONCURRENCY, total].min) do
    Thread.new do
      loop do
        job = begin
          queue.pop(true)
        rescue ThreadError
          break
        end

        begin
          download_and_convert(job[:url], job[:dest], is_shadow: job[:is_shadow])
          mutex.synchronize do
            completed += 1
            if (completed % 25).zero? || completed == total
              puts "  Progress: #{completed}/#{total}"
            end
          end
        rescue StandardError => e
          mutex.synchronize do
            failures << "#{job[:label]} (#{job[:url]}): #{e.message}"
            warn "  [!] Failed #{job[:label]}: #{e.message}"
          end
        end
      end
    end
  end

  workers.each(&:join)
  failures
end

def process_manual_medals(other_data, expected_paths)
  return if MANUAL_MEDALS.empty?

  puts 'Processing manual asset overrides...'
  MANUAL_MEDALS.each do |name, source_path|
    unless File.exist?(source_path)
      warn "  [!] Manual asset missing: #{source_path}"
      next
    end

    slug = clean_filename(name)
    dest = "other/#{slug}.webp"
    process_image_to_webp(source_path, dest, is_shadow: false)
    other_data[slug] = name
    expected_paths << dest
    puts "  [MANUAL] #{name} -> #{dest}"
  end
end

def cleanup_stale_files(expected_paths)
  removed = 0
  OUTPUT_FOLDERS.each do |folder|
    Dir.glob(File.join(folder, '*.webp')).each do |path|
      next if expected_paths.include?(path)

      File.delete(path)
      removed += 1
    end
  end
  removed
end

# --- MAIN ---

def main
  puts '---------------------------------------------------'
  puts "Fetching Pokémon GO medal data via #{API_ENDPOINT}"
  puts '---------------------------------------------------'

  OUTPUT_FOLDERS.each { |f| FileUtils.mkdir_p(f) }

  doc = fetch_parsed_page('Medals')
  general_data, type_data, tiered_jobs = collect_tiered_medals(doc)
  other_data, other_jobs = collect_other_medals

  # Sanity check so an upstream outage never wipes existing data
  if general_data.size < 40 || type_data.size < 18
    abort "Sanity check failed: got #{general_data.size} general and #{type_data.size} type medals. Aborting without modifying files."
  end

  all_jobs = tiered_jobs + other_jobs
  puts "Found #{general_data.size} general, #{type_data.size} type, #{other_data.size} other medals (#{all_jobs.size} total icons)."
  puts "Downloading and converting with #{CONCURRENCY} threads..."

  failures = run_download_jobs(all_jobs)
  unless failures.empty?
    warn "\n#{failures.size} icon(s) failed to download:"
    failures.each { |f| warn "  - #{f}" }
    abort 'Aborting metadata update and stale-file cleanup due to download failures.'
  end

  expected_paths = all_jobs.map { |j| j[:dest] }.to_set
  process_manual_medals(other_data, expected_paths)

  removed = cleanup_stale_files(expected_paths)
  puts "Removed #{removed} stale icon file(s)." if removed.positive?

  FileUtils.mkdir_p('_data')
  File.write('_data/general.json', "#{JSON.pretty_generate(general_data)}\n")
  File.write('_data/type.json', "#{JSON.pretty_generate(type_data)}\n")
  File.write('_data/other.json', "#{JSON.pretty_generate(other_data)}\n")

  puts 'Done!'
  puts "Stats: General: #{general_data.size}, Type: #{type_data.size}, Other: #{other_data.size}"
end

main if __FILE__ == $PROGRAM_NAME

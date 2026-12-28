# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'
require 'date'
require 'time'
require 'fileutils'
require 'thread'
require 'nokogiri'

module JoshStats
  # Builds the model for /stats from the public GoatCounter dashboard endpoints.
  # No API token is required; the public site exposes the same data the dashboard renders.
  class GoatCounterStats
    BASE_URL = 'https://joshbeckman.goatcounter.com'
    FIRST_DATE = Date.new(2024, 6, 16)
    CACHE_TTL = 6 * 60 * 60
    CHART_DAYS = 365
    RECENT_DAYS = 30
    WRITING_PREFIXES = %w[/blog/ /notes/ /replies/ /talks/ /proverbs/].freeze

    def initialize(site)
      @site = site
      @today = Time.now.utc.to_date
      @end_date = @today - 1
      @cache_dir = File.join(site.source, '.jekyll-cache')
      @cache_file = File.join(@cache_dir, 'goatcounter_stats.json')
      @path_info = build_path_info
    end

    def load
      cached = read_cache
      return cached if cached && cached['available'] && cached['built_at_epoch'].to_i > Time.now.to_i - CACHE_TTL

      data = build
      write_cache(data) if data && data['available']
      data
    rescue StandardError => e
      warn "[goatcounter] #{e.class}: #{e.message}"
      cached || { 'available' => false, 'message' => 'Stats are unavailable right now.' }
    end

    private

    def read_cache
      return nil unless File.file?(@cache_file)
      JSON.parse(File.read(@cache_file))
    rescue StandardError
      nil
    end

    def write_cache(data)
      FileUtils.mkdir_p(@cache_dir)
      File.write(@cache_file, JSON.pretty_generate(data))
    end

    def build
      all_daily, = fetch_totals(FIRST_DATE, @end_date)
      recent_start = @end_date - (RECENT_DAYS - 1)
      recent_total = sum_range(all_daily, recent_start, @end_date)
      all_total = all_daily.values.sum

      results = {}
      errors = []
      jobs = {
        pages_all: -> { fetch_pages(FIRST_DATE, @end_date, all_total, 2) },
        pages_recent: -> { fetch_pages(recent_start, @end_date, recent_total, 2) },
        refs_all: -> { fetch_hrows(2, FIRST_DATE, @end_date, all_total) },
        refs_recent: -> { fetch_hrows(2, recent_start, @end_date, recent_total) },
        browsers: -> { fetch_hrows(4, recent_start, @end_date, recent_total) },
        systems: -> { fetch_hrows(5, recent_start, @end_date, recent_total) },
        locations: -> { fetch_hrows(6, recent_start, @end_date, recent_total) },
        sizes: -> { fetch_hrows(8, recent_start, @end_date, recent_total) }
      }
      # Three workers keeps us under GoatCounter's polite request rate while staying quick.
      queue = Queue.new
      jobs.each { |name, fn| queue << [name, fn] }
      workers = 3.times.map do
        Thread.new do
          loop do
            name, fn = begin
              queue.pop(true)
            rescue ThreadError
              break
            end
            begin
              results[name] = fn.call
            rescue StandardError => e
              errors << "#{name}: #{e.message}"
            end
          end
        end
      end
      workers.each(&:join)
      raise "GoatCounter fetch failed (#{errors.join('; ')})" if results.empty?

      daily = {}
      all_daily.each { |day, count| daily[day] = count }
      chart_start = @end_date - (CHART_DAYS - 1)
      chart_dates = (chart_start..@end_date).map(&:to_s)
      chart_values = chart_dates.map { |day| daily[day] || 0 }

      spikes = build_spikes(daily, chart_dates, chart_values)
      spike_details = parallel_map(spikes, 3) { |spike| fetch_spike_detail(spike, daily[spike['date']].to_i) }
      spikes.each_with_index do |spike, index|
        detail = spike_details[index] || {}
        spike['number'] = index + 1
        page = detail['page']
        if page
          info = lookup_path(page['path'])
          spike['page_path'] = page['path']
          spike['page_title'] = info['title'] || page['title'] || page['path']
        end
        spike['source'] = detail['source']
        spike['visits_formatted'] = format_number(spike['visits'])
        idx = chart_dates.index(spike['date'])
        max = [chart_values.max, 1].max
        spike['x'] = chart_dates.length > 1 ? (idx.to_f / (chart_dates.length - 1) * 100.0).round(2) : 50.0
        spike['y'] = (100.0 - spike['visits'].to_f / max * 100.0).round(2)
      end

      first_visit = all_daily.select { |_, count| count.to_i > 0 }.keys.min || FIRST_DATE.to_s
      first_date = Date.parse(first_visit)
      peak_day, peak_visits = all_daily.max_by { |_, count| count.to_i }

      {
        'available' => true,
        'built_at_epoch' => Time.now.to_i,
        'fetched_at' => Time.now.utc.strftime('%B %-d, %Y at %H:%M UTC'),
        'first_date' => format_date(first_date, '%B %-d, %Y'),
        'last_date' => format_date(@end_date, '%B %-d, %Y'),
        'chart_start' => chart_start.to_s,
        'chart_end' => @end_date.to_s,
        'total_all_time' => format_number(all_total),
        'peak_day' => format_date(Date.parse(peak_day), '%B %-d, %Y'),
        'peak_visits' => format_number(peak_visits),
        'summary' => {
          'last_day' => format_number(daily[@end_date.to_s] || 0),
          'avg7' => format_number(avg_range(daily, @end_date - 6, @end_date)),
          'avg30' => format_number(avg_range(daily, @end_date - 29, @end_date)),
          'avg365' => format_number(avg_range(daily, @end_date - 364, @end_date)),
          'all_time' => format_number(all_total)
        },
        'visits_chart' => build_chart(chart_values, chart_start, group: 'visits', label: 'Visits per day, last 365 days', x_format: '%b %Y').merge(
          'spikes' => spikes.map { |s| { 'number' => s['number'], 'x' => s['x'], 'y' => s['y'] } }
        ),
        'spikes' => spikes,
        'writing_recent' => build_writing(
          results[:pages_recent] || [], recent_start, @end_date, recent_start,
          (recent_start..@end_date).map(&:to_s), 'writing-30', 'Most read writing, last 30 days', 'last 30 days'
        ),
        'writing_all' => build_writing(
          results[:pages_all] || [], FIRST_DATE, @end_date, chart_start,
          chart_dates, 'writing-all', 'Most read writing, all time', 'the last year'
        ),
        'pages_recent' => build_pages_table(results[:pages_recent] || []),
        'pages_all' => build_pages_table(results[:pages_all] || []),
        'referrers' => merge_referrers(results[:refs_recent] || [], results[:refs_all] || [], recent_total, all_total),
        'browsers' => results[:browsers] || [],
        'systems' => results[:systems] || [],
        'locations' => results[:locations] || [],
        'sizes' => results[:sizes] || []
      }
    end

    # ---- fetching ---------------------------------------------------------

    def fetch_widget(widget, start_date, end_date, total: 0, exclude: nil)
      params = {
        'widget' => widget,
        'group' => 'day',
        'period-start' => start_date.to_s,
        'period-end' => end_date.to_s,
        'max' => 10,
        'total' => total
      }
      params['exclude'] = exclude.join(',') if exclude && !exclude.empty?
      uri = URI("#{BASE_URL}/load-widget?#{URI.encode_www_form(params)}")
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 15
      http.read_timeout = 30
      req = Net::HTTP::Get.new(uri.request_uri)
      req['User-Agent'] = 'joshbeckman.org stats page'
      res = http.request(req)
      raise "HTTP #{res.code} for #{uri.path}?#{uri.query}" unless res.is_a?(Net::HTTPSuccess)
      JSON.parse(res.body)
    end

    def fetch_totals(start_date, end_date)
      resp = fetch_widget(1, start_date, end_date, total: 0)
      doc = Nokogiri::HTML.fragment(resp['html'].to_s)
      node = doc.at_css('[data-stats]')
      raw = node && node['data-stats']
      raise 'No daily stats in GoatCounter totals response' if raw.nil? || raw.empty?
      stats = JSON.parse(raw)
      daily = {}
      stats.each { |entry| daily[entry['day']] = entry['daily'].to_i }
      [daily, daily.values.sum]
    end

    def fetch_pages(start_date, end_date, total, pages = 2)
      all = []
      exclude = []
      pages.times do
        resp = fetch_widget(0, start_date, end_date, total: total, exclude: exclude)
        rows = parse_pages(resp['html'])
        break if rows.empty?
        all.concat(rows)
        exclude = all.map { |row| row['id'] }.reject(&:empty?).uniq
        break unless resp['more']
      end
      all
    end

    def fetch_hrows(widget, start_date, end_date, total)
      resp = fetch_widget(widget, start_date, end_date, total: total)
      parse_hrows(resp['html'])
    end

    def fetch_spike_detail(spike, day_total)
      pages = fetch_pages(Date.parse(spike['date']), Date.parse(spike['date']), day_total, 1)
      refs = fetch_hrows(2, Date.parse(spike['date']), Date.parse(spike['date']), day_total)
      page = pages.find { |row| writing_path?(row['path']) } || pages.first
      source = refs.find { |row| row['name'] && row['name'] != '(unknown)' && !row['name'].empty? }
      { 'page' => page, 'source' => source && source['name'] }
    rescue StandardError => e
      warn "[goatcounter] spike #{spike['date']}: #{e.message}"
      {}
    end

    # ---- parsing ----------------------------------------------------------

    def parse_pages(html)
      doc = Nokogiri::HTML.fragment(html.to_s)
      doc.css('tr[id][data-id][data-count]').map do |row|
        title_node = row.at_css('small.page-title')
        stats_node = row.at_css('[data-stats]')
        stats = if stats_node && stats_node['data-stats']
                  JSON.parse(stats_node['data-stats'])
                else
                  []
                end
        {
          'path' => row['id'].to_s,
          'id' => row['data-id'].to_s,
          'count' => row['data-count'].to_i,
          'title' => title_node ? clean_text(title_node.text) : '',
          'stats' => stats
        }
      end
    end

    def parse_hrows(html)
      doc = Nokogiri::HTML.fragment(html.to_s)
      doc.css('div[data-key]').map do |row|
        perc_node = row.at_css('.col-perc')
        name_node = row.at_css('.cutoff') || row.at_css('.col-name')
        count_nodes = row.css('.col-count')
        count_node = count_nodes.last
        {
          'key' => row['data-key'].to_s,
          'name' => name_node ? clean_text(name_node.text) : '',
          'percent' => perc_node ? perc_node.text.to_s.strip : '',
          'count' => count_node ? count_node.text.to_s.gsub(/[^0-9]/, '').to_i : 0
        }
      end
    end

    def clean_text(text)
      text.to_s.gsub(/\s+/, ' ').strip
    end

    # ---- model building ---------------------------------------------------

    def build_writing(rows, _range_start, _range_end, chart_start, chart_dates, group, title, range_label)
      seen = {}
      selected = []
      rows.each do |row|
        path = row['path'].to_s
        next unless writing_path?(path)
        next if seen[path]
        seen[path] = true
        selected << row
      end
      selected.sort_by! { |row| -row['count'] }
      max_chart_rows = 6
      out_rows = selected.first(10).each_with_index.map do |row, index|
        info = lookup_path(row['path'])
        row_title = info['title'] || row['title'] || row['path']
        out = {
          'path' => row['path'],
          'title' => row_title,
          'kind' => info['kind'].to_s,
          'visits' => format_number(row['count']),
          'count' => row['count'].to_i
        }
        if index < max_chart_rows
          daily_map = {}
          Array(row['stats']).each { |entry| daily_map[entry['day']] = entry['daily'].to_i }
          values = chart_dates.map { |day| daily_map[day] || 0 }
          chart = build_chart(values, chart_start, group: group, label: "#{row_title}, visits per day", x_format: '%b %-d')
          if info['date']
            pub_date = Date.parse(info['date']) rescue nil
            if pub_date && pub_date >= chart_start && pub_date <= chart_start + (chart_dates.length - 1) && chart_dates.length > 1
              chart['marker'] = {
                'pos' => ((pub_date - chart_start).to_f / (chart_dates.length - 1) * 100.0).round(2),
                'label' => 'published'
              }
            end
          end
          out['chart'] = chart
        end
        out
      end
      max_count = out_rows.map { |row| row['count'].to_i }.max || 0
      out_rows.each do |row|
        row['bar_width'] = max_count.positive? ? (row['count'].to_f / max_count * 100.0).round(1) : 0
      end
      {
        'id' => group,
        'title' => title,
        'range_label' => range_label,
        'rows' => out_rows,
        'charts' => out_rows.select { |row| row['chart'] }.map { |row| row['chart'].merge('path' => row['path'], 'title' => row['title']) }
      }
    end

    def build_pages_table(rows)
      seen = {}
      selected = []
      rows.each do |row|
        path = row['path'].to_s
        next if writing_path?(path)
        next if path == '/404.html' # shown as a note in the method section? keep pages readable
        next if seen[path]
        seen[path] = true
        selected << row
      end
      selected.sort_by! { |row| -row['count'] }
      rows = selected.first(10).map do |row|
        info = lookup_path(row['path'])
        {
          'path' => row['path'],
          'title' => info['title'] || row['title'] || row['path'],
          'visits' => format_number(row['count']),
          'count' => row['count'].to_i
        }
      end
      max_count = rows.map { |row| row['count'].to_i }.max || 0
      rows.each do |row|
        row['bar_width'] = max_count.positive? ? (row['count'].to_f / max_count * 100.0).round(1) : 0
      end
      rows
    end

    def merge_referrers(recent, all_time, recent_total, all_total)
      by_name = {}
      recent.each do |row|
        name = row['name'].to_s
        next if name.empty?
        by_name[name] ||= { 'name' => name }
        by_name[name]['recent_percent'] = row['percent']
        by_name[name]['recent_count'] = format_number(row['count'])
        by_name[name]['recent_count_num'] = row['count'].to_i
      end
      all_time.each do |row|
        name = row['name'].to_s
        next if name.empty?
        by_name[name] ||= { 'name' => name }
        by_name[name]['all_percent'] = row['percent']
        by_name[name]['all_count'] = format_number(row['count'])
        by_name[name]['all_count_num'] = row['count'].to_i
      end
      rows = by_name.values.sort_by { |row| [-(row['recent_count_num'] || 0), -(row['all_count_num'] || 0), row['name']] }.first(12)
      rows.each do |row|
        recent_share = recent_total.to_f.positive? ? (row['recent_count_num'].to_i / recent_total.to_f * 100.0) : 0.0
        all_share = all_total.to_f.positive? ? (row['all_count_num'].to_i / all_total.to_f * 100.0) : 0.0
        row['bar_width'] = [recent_share, all_share].max.round(1)
      end
      rows
    end

    def build_spikes(daily, chart_dates, chart_values)
      positives = chart_values.select { |v| v.to_i > 0 }.sort
      return [] if positives.empty?
      median = positives[positives.length / 2]
      threshold = [median * 2, 10].max
      candidates = chart_dates.each_with_index.select { |day, i| chart_values[i].to_i >= threshold }.map do |day, i|
        { 'date' => day, 'visits' => chart_values[i].to_i }
      end.sort_by { |entry| -entry['visits'] }
      chosen = []
      candidates.each do |candidate|
        date = Date.parse(candidate['date'])
        next unless chosen.all? { |entry| (date - Date.parse(entry['date'])).abs >= 7 }
        chosen << candidate
        break if chosen.length >= 5
      end
      chosen.sort_by { |entry| entry['date'] }
    end

    def build_chart(values, start_date, group:, label:, x_format: '%b %-d')
      n = values.length
      max = [values.max.to_i, 1].max
      points = values.each_with_index.map do |value, index|
        x = n > 1 ? index.to_f / (n - 1) * 100.0 : 50.0
        y = 100.0 - value.to_f / max * 100.0
        [x.round(2), y.round(2)]
      end
      line = points.each_with_index.map { |(x, y), index| "#{index.zero? ? 'M' : 'L'}#{x},#{y}" }.join(' ')
      area = "#{line} L#{points.last[0]},100 L#{points.first[0]},100 Z"
      yticks = [
        { 'pos' => 0.0, 'label' => format_compact(max) },
        { 'pos' => 50.0, 'label' => format_compact(max / 2.0) },
        { 'pos' => 100.0, 'label' => '0' }
      ]
      xticks = [0.0, 50.0, 100.0].map do |pos|
        date = start_date + ((n - 1) * pos / 100.0).round
        { 'pos' => pos, 'label' => date.strftime(x_format) }
      end
      {
        'values' => values.join(','),
        'start' => start_date.iso8601,
        'max' => max,
        'line' => line,
        'area' => area,
        'yticks' => yticks,
        'xticks' => xticks,
        'group' => group,
        'label' => label
      }
    end

    # ---- helpers ----------------------------------------------------------

    def build_path_info
      info = {}
      docs = []
      docs.concat(@site.posts.docs) if @site.respond_to?(:posts) && @site.posts.respond_to?(:docs)
      if @site.respond_to?(:collections)
        @site.collections.each_value { |collection| docs.concat(collection.docs) if collection.respond_to?(:docs) }
      end
      docs.concat(@site.pages) if @site.respond_to?(:pages)
      docs.each do |doc|
        next unless doc.respond_to?(:url)
        title = doc.data['title'].to_s
        next if title.empty?
        categories = Array(doc.data['categories'] || doc.data['category']).flatten.compact.map(&:to_s)
        kind = kind_for(categories, doc.url.to_s)
        date = doc.data['date']
        date_string = if date.respond_to?(:to_date)
                        date.to_date.iso8601
                      elsif date
                        date.to_s[0, 10]
                      end
        entry = { 'title' => title, 'kind' => kind, 'date' => date_string }
        path_keys(doc.url.to_s).each { |key| info[key] ||= entry }
      end
      info
    end

    def path_keys(path)
      p = path.to_s.split('?').first.to_s
      p = p.sub(/\/+\z/, '')
      p = '/' if p.empty?
      keys = [p, "#{p}/"]
      unless p.end_with?('.html')
        keys << "#{p}.html"
        if p.end_with?('/index')
          base = p.sub(/\/index\z/, '')
          keys << base << "#{base}.html"
        end
      end
      keys << p.sub(/\.html\z/, '')
      keys.uniq
    end

    def lookup_path(path)
      path_keys(path).each do |key|
        return @path_info[key] if @path_info[key]
      end
      {}
    end

    def normalize_path(path)
      p = path.to_s.split('?').first.to_s
      p = p.sub(/\/+\z/, '')
      p.empty? ? '/' : p
    end

    def writing_path?(path)
      p = normalize_path(path)
      return false unless p.start_with?('/')
      WRITING_PREFIXES.any? { |prefix| p.start_with?(prefix) }
    end

    def kind_for(categories, url)
      cats = categories.map(&:downcase)
      return 'blog' if cats.include?('blog')
      return 'note' if cats.include?('notes') || cats.include?('note')
      return 'reply' if cats.include?('replies') || cats.include?('reply')
      return 'talk' if cats.include?('talks') || cats.include?('talk')
      return 'proverb' if cats.include?('proverbs') || cats.include?('proverb')
      return 'exercise' if cats.include?('exercise')
      p = normalize_path(url)
      return 'blog' if p.start_with?('/blog/')
      return 'note' if p.start_with?('/notes/')
      return 'reply' if p.start_with?('/replies/')
      ''
    end

    def sum_range(daily, start_date, end_date)
      (start_date..end_date).sum { |date| daily[date.to_s].to_i }
    end

    def avg_range(daily, start_date, end_date)
      days = (start_date..end_date).to_a
      return 0 if days.empty?
      (sum_range(daily, start_date, end_date).to_f / days.length).round
    end

    def parallel_map(items, limit = 3, &block)
      return [] if items.empty?
      queue = Queue.new
      items.each_with_index { |item, index| queue << [item, index] }
      results = Array.new(items.length)
      workers = [limit, items.length].min.times.map do
        Thread.new do
          loop do
            item, index = begin
              queue.pop(true)
            rescue ThreadError
              break
            end
            results[index] = block.call(item)
          end
        end
      end
      workers.each(&:join)
      results
    end

    def format_number(number)
      number.to_i.to_s.gsub(/\B(?=(\d{3})+(?!\d))/, ',')
    end

    def format_compact(number)
      value = number.to_f
      return '0' if value.zero?
      if value >= 1000
        text = format('%.1f', value / 1000.0).sub(/\.0\z/, '')
        "#{text}k"
      elsif value == value.to_i
        value.to_i.to_s
      else
        value.round(1).to_s
      end
    end

    def format_date(date, format)
      date.strftime(format)
    end
  end
end

Jekyll::Hooks.register :site, :post_read do |site|
  page = site.pages.find { |p| p.data['layout'] == 'Stats' || p.url == '/stats/' || p.url == '/stats' }
  next unless page
  page.data['stats'] = JoshStats::GoatCounterStats.new(site).load
end

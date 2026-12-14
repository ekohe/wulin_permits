# frozen_string_literal: true

module WulinPermits
  # Which permissions a user needs to open a screen, to see and run a grid action, or to use a
  # button a panel partial renders. Registered with WulinAgent when that gem is loaded; the agent
  # shows it to admins only.
  class PermissionTools
    NAME = "find_permission"

    # Controller methods wulin_permits answers with the screen's read/cud permission
    # instead of "<controller>#<method>".
    CRUD_METHODS = %w[index show new edit create update destroy wulin_master_new_form wulin_master_edit_form].freeze

    # Stands in for the user an action's authorized? lambda receives and
    # records every permission the lambda asks for.
    class Probe
      attr_reader :names

      def initialize
        @names = []
      end

      def has_permission_with_name?(name)
        @names << name
        false
      end

      def admin?
        false
      end
    end

    class << self
      def build
        return [] unless defined?(WulinAgent::ToolSpec)

        [WulinAgent::ToolSpec.new(
          name: NAME, controller: nil, operation: "search", subject: "permissions",
          description: "Admin only. Given a screen, a grid action, or a button on a panel, by its name or by the " \
            "label users see (a button's title such as \"Duplicate\" or \"Export PDF\", a screen's title), " \
            "return the permissions a user needs to open that screen or to see and run that action. " \
            "A label can match several grids or panels: each match names its controller and its grid or " \
            "panel, so pick the one the user means. When the user names an action and a screen, pass the " \
            "action as name and the screen as screen. A user needs every permission listed for a match.",
          mutating: false,
          permission: nil,
          params_schema: {
            properties: {
              name: {type: "string", description: 'Screen, grid action, or panel button, by name or label, e.g. "people", "team_movement_duplicate", "Duplicate" or "Export PDF".'},
              screen: {type: "string", description: 'Only for an action: the screen it is used on, by name or title, e.g. "AtlasPiafScreen". Omit to get every screen that shows the action.'}
            },
            required: ["name"]
          },
          callable: ->(params, _user) { search(params["name"], params["screen"]) }
        )]
      end

      private

      def search(name, screen)
        query = normalize(name)
        screens = matching_screens(query.delete_suffix("_screen"), name)
        wanted = (matching_screens(normalize(screen).delete_suffix("_screen"), screen).map { |match| match["screen"] } if screen.present?)
        return {"error" => "No screen matches #{screen.inspect}."} if screen.present? && wanted.empty?

        actions = matching_actions(query, wanted)
        return {"error" => "No screen or action matches #{name.inspect}#{" on #{screen}" if wanted}."} if screens.empty? && actions.empty?

        {"screens" => screens, "actions" => actions}
      end

      def normalize(text)
        text.to_s.strip.underscore.gsub(/[\s-]+/, "_")
      end

      # Screen#read opens the screen; Screen#cud lets the user create, edit and delete in it.
      # Screen.screens only contains classes already referenced. Development does not
      # eager load, so an engine screen such as AtlasChangeScreen is missing until
      # its constant is resolved.
      def matching_screens(query, original)
        WulinAgent::Catalog.all
        klasses = Array(WulinMaster::Screen.screens) | screen_classes_for(query, original)
        klasses.filter_map do |klass|
          screen = WulinMaster::Utilities.get_screen_name(klass.name.to_s)
          next unless [screen, normalize(klass.title)].include?(query)

          {"screen" => screen, "title" => klass.title, "read" => permission_for(screen, "read", klass), "create_edit_delete" => permission_for(screen, "cud", klass)}
        end
      end

      def screen_classes_for(query, original)
        stripped = original.to_s.strip
        names = []
        names << stripped if stripped.end_with?("Screen")
        [query, query.singularize].uniq.each { |candidate| names << "#{candidate.camelize}Screen" }
        names.uniq.filter_map do |const_name|
          klass = const_name.safe_constantize
          klass if klass.is_a?(Class) && klass < WulinMaster::Screen
        end
      end

      # A screen may name its permissions with permission_key (features_overview#read) instead of
      # the name taken from its class (overview#read). Hosts that never declare the key keep the class name.
      def permission_for(screen_name, kind, klass = nil)
        klass ||= Array(WulinMaster::Screen.screens).find do |candidate|
          WulinMaster::Utilities.get_screen_name(candidate.name.to_s) == screen_name
        end
        key = klass.respond_to?(:permission_key) ? klass.permission_key.presence : nil
        "#{key || screen_name}##{kind}"
      end

      # An action answers to its name and to the title its button shows.
      # With wanted (screen names), only actions shown on one of those screens, listed for those.
      # A panel button is an action too: it lives in the panel's haml, not in a grid's actions_pool.
      def matching_actions(query, wanted)
        grid_actions(query, wanted) + panel_actions(query, wanted)
      end

      def grid_actions(query, wanted)
        WulinAgent::Catalog.all.uniq(&:grid_class).flat_map do |grid|
          grid.grid_class.actions_pool
            .select { |action| [action[:name].to_s, normalize(action[:title])].include?(query) }
            .filter_map { |action| describe_action(grid, action, wanted) }
        end
      end

      # Every screen that hosts the grid, narrowed by the action's only:/except: the way WulinMaster shows it.
      def action_screens(grid, action)
        screen_name = ->(class_name) { WulinMaster::Utilities.get_screen_name(class_name.to_s) }
        hosts = Array(WulinMaster::Screen.screens).select { |klass| Array(klass.components_pool).include?(grid.grid_class) }.map { |klass| screen_name.call(klass.name) }
        (Array(action[:only]).map(&screen_name).presence || hosts.presence || [grid.screen_name]) - Array(action[:except]).map(&screen_name)
      end

      def describe_action(grid, action, wanted)
        name = action[:name].to_s
        screens = action_screens(grid, action)
        screens &= wanted if wanted
        return if screens.empty?

        sensitive = WulinMaster::GridActions::SENSITIVE_ACTIONS.include?(name)
        probed = probe(action[:authorized?])
        endpoints = sensitive ? [] : endpoints(grid, name)
        required = screens.flat_map { |screen| [permission_for(screen, "read"), (permission_for(screen, "cud") if sensitive)] } + Array(probed) + endpoints.map { |endpoint| endpoint["permission"] }

        {
          "controller" => grid.controller,
          "grid" => grid.grid_class.name,
          "grid_title" => grid.grid_class.title,
          "action" => name,
          "label" => action[:title],
          "screens" => screens,
          "permissions" => required.compact.uniq,
          "endpoints" => endpoints.presence,
          "note" => ("authorized? could not be evaluated; read it in #{grid.grid_class.name}" if probed.nil?)
        }.compact
      end

      # What the action calls on the server, with the permission each call needs
      # (none when the controller skips create_permissions for it).
      # The action's own script names its endpoints. Without a script, the
      # controller method the action's name points to stands in.
      def endpoints(grid, name)
        calls = script_calls(name).presence || named_call(grid, name)
        calls.map do |endpoint, controller, method|
          {"endpoint" => endpoint, "permission" => ("#{controller.controller_name}##{method}" if gated?(controller, method))}.compact
        end
      end

      # The script is the app or engine file that registers the action under its name (compiled bundles are not
      # scanned), plus any shared helper scripts it imports or calls (e.g. window.sharePiafPreview). Its URLs are
      # built from pieces ("/piaf_attachments/" + id + "/upload_revised_file"), so a route counts as called when all
      # of its fixed path segments appear in a script as path pieces.
      # A screen controller's index/show/create/update/destroy are left out: the screen's read/cud permission covers them.
      def script_calls(name)
        route_calls(action_scripts(name))
      end

      # One entry per route whose path the sources call. The permission is filled in later, and left
      # off when the controller skips create_permissions for that method.
      def route_calls(sources)
        sources = Array(sources).compact
        sources.reject!(&:blank?)
        return [] if sources.empty?

        Rails.application.routes.routes.filter_map do |route|
          controller_path, method = route.defaults.values_at(:controller, :action)
          path = route.path.spec.to_s.delete_suffix("(.:format)")
          next if controller_path.blank? || sources.none? { |source| calls?(source, path) }

          controller = "#{controller_path}_controller".camelize.safe_constantize
          next unless controller
          # index/show/create/update/destroy on a screen controller are the screen's read and cud
          # permissions. The same names on another controller are that controller's own actions.
          next if CRUD_METHODS.include?(method) && controller <= WulinMaster::ScreenController

          ["#{route.verb} #{path}", controller, method]
        end
      end

      def action_scripts(name)
        scripts = all_scripts
        registered = /name:\s*["']#{Regexp.escape(name)}["']/
        entry, = scripts.find { |_file, source| source.match?(registered) }
        return [] unless entry

        helpers = helper_exports(scripts)
        visited = [entry]
        queue = [entry]
        while (file = queue.shift)
          referenced_scripts(file, scripts[file], scripts, helpers).each do |target|
            next if visited.include?(target)

            visited << target
            queue << target
          end
        end
        visited.map { |file| scripts[file] }
      end

      def all_scripts
        source_roots.flat_map { |root| Dir.glob(root.join("app/assets/javascripts/**/*.js").to_s) }
          .to_h { |file| [File.expand_path(file), File.read(file)] }
      end

      def source_roots
        [Rails.root, *Rails.application.railties.select { |railtie| railtie.is_a?(Rails::Engine) }.map(&:root)].uniq
      end

      # Standalone helper files expose globals via window.<name> = ... (esbuild scopes each file);
      # wulin_master's own UI globals and action/behavior files are excluded.
      def helper_exports(scripts)
        framework_root = defined?(WulinMaster::Engine) && "#{File.expand_path(WulinMaster::Engine.root)}/"
        exports = Hash.new { |hash, key| hash[key] = [] }

        scripts.each do |file, source|
          next if (framework_root && file.start_with?(framework_root)) || source.match?(/\bWulinMaster\.(?:actions|behaviors)\./)

          source.scan(/\b(?:window|globalThis)\.([A-Za-z_$][\w$]*)\s*=(?!=)/).flatten.uniq.each do |ident|
            exports[ident] << file
          end
        end

        exports
      end

      def referenced_scripts(file, source, scripts, helpers)
        imported = source.scan(/\bimport\s+(?:[\s\S]*?\s+from\s+)?["'](\.[^"']+)["']/).flatten.filter_map do |rel|
          base = File.expand_path(rel, File.dirname(file))
          [base, "#{base}.js"].find { |candidate| scripts.key?(candidate) }
        end
        called = helpers.each_with_object([]) do |(ident, files), acc|
          acc.concat(files) if source.match?(/(?:(?:\b(?:window|globalThis)\.)|(?<![\w$.]))#{Regexp.escape(ident)}\s*\??[(.]/m)
        end
        (imported + called).uniq
      end

      # Fixed segments must sit side by side ("/team_movements/duplicate"); only a
      # dynamic segment (:id) may have other code between its neighbours.
      def calls?(source, path)
        segments = path.split("/").reject { |segment| segment.empty? || segment.start_with?("(") }
        # "/" has no segment, so it would match every URL. A path of only :id is the same.
        return false if segments.empty? || segments.all? { |segment| segment.start_with?(":", "*") }

        body = segments.map { |segment| segment.start_with?(":", "*") ? "\0" : Regexp.escape(segment) }.join("/").gsub("/\0", "[\\s\\S]{0,400}?")
        lead = (segments.size > 1) ? "[\"'`/]" : "/"
        source.match?(/#{lead}#{body}(?=["'`\/?.$]|\z)/)
      end

      # Without a script: the controller method of the action's name, or of its name
      # without the model prefix (team_movement_duplicate -> TeamMovementsController#duplicate).
      def named_call(grid, name)
        controller = grid.controller_class
        method = [name, name.delete_prefix("#{grid.controller.singularize}_")].find { |candidate| controller&.action_methods&.include?(candidate) }
        method ? [["#{controller.name}##{method}", controller, method]] : []
      end

      # wulin_permits adds the before_action create_permissions, which requires
      # "<controller>#<method>". skip_before_action removes it for the whole
      # controller or, with only:/except:, for some methods; Rails' own callback conditions say which.
      def gated?(controller, method)
        callback = controller._process_action_callbacks.find { |candidate| candidate.filter == :create_permissions }
        return false unless callback

        instance = controller.new
        instance.action_name = method
        callback.send(:conditions_lambdas).all? { |condition| condition.call(instance, nil) }
      end

      # The permission names an authorized? lambda asks for ([] when the action
      # has none), or nil when the lambda needs more than a permission check.
      def probe(authorized)
        return [] unless authorized.is_a?(Proc)

        Probe.new.tap { |user| authorized.call(user) }.names
      rescue
        nil
      end

      # A panel renders app/views/panel_partials/_<name>.html.haml. Its buttons are the actions
      # (Export PDF, Create MR): the click handler, in the partial or in a script that names the
      # button, calls the endpoint. A button that never calls the server is only the screen's read.
      def panel_actions(query, wanted)
        load_panels!
        scripts = nil
        Array(WulinMaster::Panel.panels).flat_map do |panel_class|
          path = panel_partial(panel_class)
          next [] unless path

          source = File.read(path)
          matches = buttons_in(source).select { |button| button_matches?(button, query) }.uniq { |button| [button[:id], button[:label]] }
          next [] if matches.empty?

          scripts ||= frontend_scripts
          matches.filter_map { |button| describe_panel_action(panel_class, button, source, path, scripts, wanted) }
        end
      end

      # Screens reference their panels, which is enough once those screens are loaded. app/panels
      # is loaded too, so a panel whose screen file has not been referenced yet is still found.
      def load_panels!
        WulinAgent::Catalog.all
        return unless defined?(Rails) && Rails.respond_to?(:autoloaders)

        Rails.autoloaders.main.dirs.grep(%r{/app/panels\z}).each do |dir|
          Rails.autoloaders.main.eager_load_dir(dir)
        end
      end

      def panel_partial(panel_class)
        partial = panel_class.partial.presence if panel_class.respond_to?(:partial)
        partial ||= panel_class.name.to_s.sub(/Panel\z/, "").sub(/\A.*::/, "").underscore
        source_roots.each do |root|
          path = root.join("app/views/panel_partials/_#{partial}.html.haml")
          return path.to_s if path.file?
        end
        nil
      end

      def button_matches?(button, query)
        names = [normalize(button[:label])]
        names << normalize(button[:id]) if button[:id]
        names.include?(query)
      end

      def describe_panel_action(panel_class, button, source, path, scripts, wanted)
        screens = panel_screens(panel_class)
        screens &= wanted if wanted
        return if screens.empty?

        calls = route_calls(handler_sources(button, source, path, scripts))
        return if calls.empty?

        endpoints = calls.map do |endpoint, controller, method|
          {"endpoint" => endpoint, "permission" => ("#{controller.controller_name}##{method}" if gated?(controller, method))}.compact
        end
        controllers = calls.map { |_endpoint, controller, _method| controller.controller_name }.uniq
        required = screens.map { |screen| permission_for(screen, "read") } + endpoints.map { |endpoint| endpoint["permission"] }

        {
          "panel" => panel_class.name,
          "controller" => (controllers.first if controllers.one?),
          "action" => (button[:id] || normalize(button[:label])).to_s,
          "label" => button[:label],
          "screens" => screens,
          "permissions" => required.compact.uniq,
          "endpoints" => endpoints
        }.compact
      end

      def panel_screens(panel_class)
        Array(WulinMaster::Screen.screens).select { |klass| Array(klass.panel_configs).any? { |config| config[:class] == panel_class } }
          .map { |klass| WulinMaster::Utilities.get_screen_name(klass.name.to_s) }
      end

      # The partial itself (inline script) and any app script that names the button, including
      # app/assets/javascripts where a host keeps its scripts beside the grid actions.
      def frontend_scripts
        source_roots.flat_map { |root|
          Dir.glob(root.join("app/{javascript,assets/javascripts}/**/*.js").to_s)
        }.to_h { |file| [File.expand_path(file), File.read(file)] }
      end

      # The id's click handler wins over a shared class. The handler's own helpers in the same
      # file count: $exportBtn.on("click", exportPdf) posts from inside exportPdf.
      def handler_sources(button, source, path, scripts)
        selectors = []
        selectors << "##{button[:id]}" if button[:id]
        button[:classes].each { |css| selectors << ".#{css}" }
        files = [source]
        needle = button[:id].presence || button[:classes].max_by(&:length)
        scripts.each { |file, text| files << text if file != File.expand_path(path) && needle && text.include?(needle) } if needle

        selectors.lazy.filter_map { |selector|
          bodies = files.flat_map { |text| click_handlers(text, selector) }
          bodies.map { |body| with_callees(files.find { |text| text.include?(body) } || source, body) }.presence
        }.first || []
      end

      def click_handlers(source, selector)
        quoted = Regexp.escape(selector)
        vars = source.scan(/([A-Za-z_$][\w$]*)\s*=\s*\$\([^;\n]{0,200}?["']#{quoted}["']/).flatten
        vars += source.scan(/([A-Za-z_$][\w$]*)\s*=\s*\$[A-Za-z_$][\w$]*\s*\.\s*find\(\s*["']#{quoted}["']/).flatten
        patterns = vars.uniq.flat_map { |var|
          escaped = Regexp.escape(var)
          [/#{escaped}\s*\.\s*on\(\s*["']click["']\s*,\s*/, /#{escaped}\s*\.\s*click\(\s*/]
        }
        patterns << /\.on\(\s*["']click["']\s*,\s*["']#{quoted}["']\s*,\s*/
        patterns << /\$\(\s*["']#{quoted}["']\s*\)\s*\.\s*on\(\s*["']click["']\s*,\s*/
        patterns << /\$\(\s*["']#{quoted}["']\s*\)\s*\.\s*click\(\s*/
        patterns.flat_map { |pattern| scan_matches(source, pattern).filter_map { |match| handler_at(source, match.end(0)) } }.uniq
      end

      def scan_matches(source, pattern)
        source.to_enum(:scan, pattern).map { Regexp.last_match }
      end

      def handler_at(source, index)
        rest = source[index..]
        if (match = rest.match(/\Afunction\s*\([^)]*\)\s*\{/))
          extract_block(source, index + match.end(0) - 1)
        elsif (match = rest.match(/\A([A-Za-z_$][\w$]*)/))
          function_body(source, match[1])
        end
      end

      def function_body(source, name)
        ident = Regexp.escape(name)
        match = source.match(/\bfunction\s+#{ident}\s*\([^)]*\)\s*\{/) ||
          source.match(/(?:\b(?:var|let|const)\s+)?\b#{ident}\s*=\s*function\s*\([^)]*\)\s*\{/)
        extract_block(source, match.end(0) - 1) if match
      end

      # Braces inside strings, comments, template literals and regex literals are not the
      # function's. A regex is what makes `/filename="([^"]+)"/` not open a string.
      def extract_block(source, open_brace)
        depth = 0
        i = open_brace
        while i < source.length
          char = source[i]
          if char == "{"
            depth += 1
          elsif char == "}"
            depth -= 1
            return source[open_brace..i] if depth.zero?
          elsif char == "/" && source[i + 1] == "/"
            i = source.index("\n", i) || (source.length - 1)
          elsif char == "/" && source[i + 1] == "*"
            i = (source.index("*/", i + 2) || (source.length - 2)) + 1
          elsif char == "/" && regex_start?(source, i)
            i = skip_js_regex(source, i)
          elsif char == "'" || char == '"' || char == "`"
            i = skip_js_string(source, i)
          end
          i += 1
        end
        nil
      end

      # `/.../` after `(`, `=`, or the start of an expression. `a / b` is division and stays.
      def regex_start?(source, index)
        j = index - 1
        j -= 1 while j >= 0 && source[j].match?(/\s/)
        return true if j.negative?

        return true if "([,=:;?&|!{^~+%*-".include?(source[j])

        source[[j - 12, 0].max..j].match?(/\b(?:return|case|throw|else|typeof|void|delete|yield)\s*\z/)
      end

      def skip_js_regex(source, start)
        i = start + 1
        in_class = false
        while i < source.length
          char = source[i]
          if char == "\\"
            i += 2
            next
          elsif char == "[" && !in_class
            in_class = true
          elsif char == "]" && in_class
            in_class = false
          elsif char == "/" && !in_class
            return i
          elsif char == "\n"
            return start
          end
          i += 1
        end
        start
      end

      def skip_js_string(source, start)
        quote = source[start]
        i = start + 1
        while i < source.length
          return i if source[i] == quote && source[i - 1] != "\\"
          i += 1
        end
        source.length - 1
      end

      def with_callees(source, body)
        return "" unless body

        seen = {}
        parts = []
        queue = [body]
        while (text = queue.shift)
          parts << text
          text.scan(/\b([A-Za-z_$][\w$]*)\s*\(/).flatten.uniq.each do |name|
            next if seen[name]

            seen[name] = true
            callee = function_body(source, name)
            queue << callee if callee
          end
        end
        parts.join("\n")
      end

      # :css and :javascript filters are not buttons. A material-icons ligature (mail_outline) is
      # not part of the label; the words after it are ("Generate Email Report").
      def buttons_in(source)
        lines = source.lines
        buttons = []
        skip_indent = nil
        index = 0
        while index < lines.length
          line = lines[index]
          content_at = line.index(/\S/)
          if skip_indent
            if content_at && content_at <= skip_indent
              skip_indent = nil
            else
              index += 1
              next
            end
          end
          if line.strip.match?(/\A:(?:css|javascript|coffee|ruby|plain|markdown|erb|sass|scss)\b/)
            skip_indent = content_at
            index += 1
            next
          end
          unless line.match?(/^\s*%button(?:[.#][\w-]+|\s|\{|\z)/)
            index += 1
            next
          end

          button, index = read_button(lines, index)
          buttons << button if button[:label].present?
        end
        buttons
      end

      def read_button(lines, index)
        line = lines[index]
        indent = line.index(/\S/) || 0
        rest = line.strip.delete_prefix("%button")
        classes = []
        id = nil
        while (mark = rest.match(/\A([.#])([\w-]+)/))
          mark[1] == "#" ? id = mark[2] : classes << mark[2]
          rest = rest[mark.end(0)..]
        end
        attrs, text = split_attrs(rest)
        id ||= attrs[/\bid:\s*["']([^"']+)["']/, 1]
        text = text.strip
        dynamic = text.start_with?("=")
        text = "" if dynamic
        index += 1
        if text.empty? && !dynamic
          parts = []
          while index < lines.length
            body = lines[index]
            at = body.index(/\S/)
            break if body.strip.present? && at && at <= indent

            parts << visible_text(body)
            index += 1
          end
          text = parts.join(" ").squish
        end
        [{id: id, classes: classes, label: text}, index]
      end

      def split_attrs(rest)
        stripped = rest.lstrip
        return ["", rest] unless stripped.start_with?("{")

        depth = 0
        stripped.each_char.with_index do |char, at|
          depth += 1 if char == "{"
          depth -= 1 if char == "}"
          return [stripped[0..at], stripped[(at + 1)..].to_s] if depth.zero?
        end
        [stripped, ""]
      end

      def visible_text(line)
        stripped = line.strip
        return "" if stripped.empty? || stripped.start_with?("-", "/", "=") || stripped.match?(/\.material-icons\b/)
        return stripped unless stripped.start_with?("%", ".", "#")

        rest = stripped.sub(/\A[%#.]?[\w-]*/, "").sub(/\A(?:[.#][\w-]+)*/, "")
        _attrs, text = split_attrs(rest)
        text = text.strip
        text.start_with?("=") ? "" : text
      end
    end
  end
end

# frozen_string_literal: true

module WulinPermits
  # Which permissions a user needs to open a screen or to see and run a grid action.
  # Registered with WulinAgent when that gem is loaded; the agent shows it to admins only.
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
          description: "Admin only. Given a screen or a grid action, by its name or by the label users see " \
            "(a button's title such as \"Duplicate\", a screen's title), return the permissions a " \
            "user needs to open that screen or to see and run that action. " \
            "A label can match several grids: each match names its controller and grid, so pick the one " \
            "the user means. When the user names an action and a screen, pass the action as name and the " \
            "screen as screen. A user needs every permission listed for a match.",
          mutating: false,
          permission: nil,
          params_schema: {
            properties: {
              name: {type: "string", description: 'Screen or action name or label, e.g. "people", "team_movement_duplicate" or "Duplicate".'},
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

          {"screen" => screen, "title" => klass.title, "read" => "#{screen}#read", "create_edit_delete" => "#{screen}#cud"}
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

      # An action answers to its name and to the title its button shows.
      # With wanted (screen names), only actions shown on one of those screens, listed for those.
      def matching_actions(query, wanted)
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
        required = screens.flat_map { |screen| ["#{screen}#read", ("#{screen}#cud" if sensitive)] } + Array(probed) + endpoints.map { |endpoint| endpoint["permission"] }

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
      # CRUD and read routes are left out: the screen's read/cud permission covers them.
      def script_calls(name)
        sources = action_scripts(name)
        return [] if sources.empty?

        Rails.application.routes.routes.filter_map do |route|
          controller_path, method = route.defaults.values_at(:controller, :action)
          path = route.path.spec.to_s.delete_suffix("(.:format)")
          next if controller_path.blank? || CRUD_METHODS.include?(method) || sources.none? { |source| calls?(source, path) }

          controller = "#{controller_path}_controller".camelize.safe_constantize
          ["#{route.verb} #{path}", controller, method] if controller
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
        roots = [Rails.root, *Rails.application.railties.select { |railtie| railtie.is_a?(Rails::Engine) }.map(&:root)].uniq
        roots.flat_map { |root| Dir.glob(root.join("app/assets/javascripts/**/*.js").to_s) }
          .to_h { |file| [File.expand_path(file), File.read(file)] }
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
    end
  end
end

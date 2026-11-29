module Fusebox
  # Marks an instance method to be wrapped with a circuit breaker.
  #
  # The enclosing type must `include Fusebox` so the `finished` macro hook
  # generates the circuit-breaker wrapper around each annotated method.
  #
  # ```
  # class Payments
  #   include Fusebox
  #
  #   @[Fusebox::Breaker(
  #     failures: 5,
  #     within: 10.seconds,
  #     cooldown: 30.seconds,
  #     fallback: :charge_fallback,
  #     on_open: :circuit_opened,
  #   )]
  #   def charge(amount : Int32) : String
  #     # ...
  #   end
  # end
  # ```
  annotation Breaker
  end

  # Invokes an optional lifecycle handler.
  #
  # The handler may be defined with zero arguments or with one argument:
  # the error for failure/open/reject events, or the circuit key for
  # close/half-open events. Handler exceptions are deliberately swallowed so
  # observability hooks can never alter the protected call path.
  macro fusebox_invoke_handler(handler, argument)
    {% handler_methods = @type.methods.select { |method| method.name == handler.id } %}
    {% takes_argument = handler_methods.empty? || handler_methods.any? { |method| method.args.size > 0 || method.splat_index || method.double_splat } %}
    begin
      {% if takes_argument %}
        {{handler.id}}({{argument}})
      {% else %}
        {{handler.id}}
      {% end %}
    rescue
    end
  end

  # Invokes a configured fallback. The fallback may take the error as its only
  # argument, or take no arguments at all.
  macro fusebox_fallback(fallback, error)
    {% fallback_methods = @type.methods.select { |method| method.name == fallback.id } %}
    {% takes_argument = fallback_methods.empty? || fallback_methods.any? { |method| method.args.size > 0 || method.splat_index || method.double_splat } %}
    {% if takes_argument %}
      return {{fallback.id}}({{error}})
    {% else %}
      return {{fallback.id}}
    {% end %}
  end

  macro included
    {% verbatim do %}
      macro finished
        {% allowed_names = ["failures", "within", "cooldown", "fallback", "on_open", "on_half_open", "on_close", "on_failure", "on_reject", "key"] %}

        {% for method in @type.methods %}
          {% annotations = method.annotations(::Fusebox::Breaker) %}
          {% if !annotations.empty? %}
            {% if annotations.size > 1 %}
              {% raise "duplicate @[Fusebox::Breaker] annotation on #{@type}##{method.name}" %}
            {% end %}

            {% ann = annotations.first %}

            {% unless ann.args.empty? %}
              {% raise "@[Fusebox::Breaker] does not accept positional arguments on #{@type}##{method.name}" %}
            {% end %}

            {% for option_name in ann.named_args.keys %}
              {% unless allowed_names.includes?(option_name.stringify) %}
                {% raise "unknown @[Fusebox::Breaker] option `#{option_name.id}` for #{@type}##{method.name}" %}
              {% end %}
            {% end %}

            {% if method.name == "initialize" %}
              {% raise "@[Fusebox::Breaker] cannot wrap #{@type}#initialize" %}
            {% end %}

            {% if method.abstract? %}
              {% raise "cannot wrap abstract method #{@type}##{method.name}" %}
            {% end %}

            {% captured_block = method.block_arg && method.block_arg.internal_name.stringify != "" %}
            {% if captured_block && !method.block_arg.restriction %}
              {% raise "cannot wrap #{@type}##{method.name}: give the captured block parameter a type or use an anonymous `&` block" %}
            {% end %}

            {% default_key = "#{@type.name}##{method.name}" %}

            {% if method.visibility == :private %}private{% elsif method.visibility == :protected %}protected{% end %} def {{method.name}}(
              {% for argument, index in method.args %}
                {% if method.splat_index && index == method.splat_index %}
                  *{{argument.internal_name}}{% if argument.restriction %} : {{argument.restriction}}{% end %},
                {% else %}
                  {% if argument.name.stringify != argument.internal_name.stringify %}{{argument.name}} {% end %}{{argument.internal_name}}{% if argument.restriction %} : {{argument.restriction}}{% end %}{% if argument.default_value %} = {{argument.default_value}}{% end %},
                {% end %}
              {% end %}
              {% if method.double_splat %}**{{method.double_splat.internal_name}}{% if method.double_splat.restriction %} : {{method.double_splat.restriction}}{% end %},{% end %}
              {% if captured_block %}&__fusebox_block : {{method.block_arg.restriction}}{% elsif method.accepts_block? %}&{% end %}
            ){% if !method.return_type.is_a?(Nop) %} : {{method.return_type}}{% end %}{% if !method.free_vars.empty? %} forall {{method.free_vars.splat}}{% end %}
              __fusebox_config = ::Fusebox::Config.new(
                key: {% if ann[:key] %}({{ann[:key]}}).to_s{% else %}{{default_key}}{% end %},
                {% if ann[:failures] %}failures: {{ann[:failures]}},{% end %}
                {% if ann[:within] %}within: {{ann[:within]}},{% end %}
                {% if ann[:cooldown] %}cooldown: {{ann[:cooldown]}},{% end %}
              )
              __fusebox_circuit = ::Fusebox.circuit_for(__fusebox_config)
              __fusebox_ticket = __fusebox_circuit.acquire

              if __fusebox_ticket.rejected?
                __fusebox_error = ::Fusebox::CircuitOpenError.new(__fusebox_config.key, __fusebox_ticket.remaining)

                {% if ann[:on_reject] %}
                  fusebox_invoke_handler({{ann[:on_reject]}}, __fusebox_error)
                {% end %}

                {% if ann[:fallback] %}
                  fusebox_fallback({{ann[:fallback]}}, __fusebox_error)
                {% else %}
                  raise __fusebox_error
                {% end %}
              end

              {% if ann[:on_half_open] %}
                if __fusebox_ticket.half_open?
                  fusebox_invoke_handler({{ann[:on_half_open]}}, __fusebox_config.key)
                end
              {% end %}

              begin
                __fusebox_result = previous_def(
                  {% for argument, index in method.args %}
                    {% if method.splat_index && index == method.splat_index %}
                      {% if argument.internal_name.stringify != "" %}*{{argument.internal_name}},{% end %}
                    {% elsif method.splat_index && index > method.splat_index %}
                      {{argument.name}}: {{argument.internal_name}},
                    {% else %}
                      {{argument.internal_name}},
                    {% end %}
                  {% end %}
                  {% if method.double_splat %}**{{method.double_splat.internal_name}},{% end %}
                  {% if captured_block %}&__fusebox_block{% end %}
                ){% if method.accepts_block? && !captured_block %} { |*__fusebox_block_args| yield *__fusebox_block_args }{% end %}
              rescue __fusebox_error : Exception
                {% if ann[:on_failure] %}
                  fusebox_invoke_handler({{ann[:on_failure]}}, __fusebox_error)
                {% end %}

                __fusebox_transition = __fusebox_circuit.record_failure(__fusebox_ticket)
                if __fusebox_transition == :opened
                  {% if ann[:on_open] %}
                    fusebox_invoke_handler({{ann[:on_open]}}, __fusebox_error)
                  {% end %}
                end

                {% if ann[:fallback] %}
                  fusebox_fallback({{ann[:fallback]}}, __fusebox_error)
                {% else %}
                  raise __fusebox_error
                {% end %}
              else
                __fusebox_transition = __fusebox_circuit.record_success(__fusebox_ticket)
                if __fusebox_transition == :closed
                  {% if ann[:on_close] %}
                    fusebox_invoke_handler({{ann[:on_close]}}, __fusebox_config.key)
                  {% end %}
                end

                __fusebox_result
              end
            end
          {% end %}
        {% end %}

        {% for class_method in @type.class.methods %}
          {% if class_method.annotation(::Fusebox::Breaker) %}
            {% raise "@[Fusebox::Breaker] is only supported on instance methods, not #{@type}.#{class_method.name}" %}
          {% end %}
        {% end %}
      end
    {% end %}
  end
end

defmodule HomelabWeb.NoDaisyUITest do
  @moduledoc """
  Fails if any daisyUI class can reach a page: every `.ex` and `.heex` file under
  `lib/homelab_web/` is read and every class value in it is checked with
  `HomelabWeb.DaisyClasses.daisy?/1`, the one definition of "daisyUI".

  A class value is any of:

    * a `class` or `*_class` attribute in a HEEx template, as a string or as an expression
      (string literals, class lists, `&&`/`||`/`if`/`case`/`cond` branches, `<>`, and
      interpolations);
    * a component attribute that the component puts into a class, found by following the
      component's own `class={...}` expressions back to its assigns (`<.icon name="...">`,
      `<.redeploy_button size="...">`), repeated until no new attribute is found;
    * an attr's `default:` and `values:` and an `assign/3` in the component's body, when the
      assign is used in a class;
    * the strings returned by any function a class expression calls, followed through
      module attributes and into other modules under `lib/homelab_web/`;
    * a `class:`, `*_class:` or `transition:` keyword or map value in Elixir code, and the
      class arguments of `JS.add_class/remove_class/toggle_class/transition`;
    * the `class` attributes inside an Elixir string that holds HTML.

  A class string built around an interpolation (`"badge-\#{tone}"`, `"btn-" <> size`) cannot
  be checked token by token, so its static prefix is checked instead: a prefix that is a
  daisyUI class name followed by the interpolation fails. A static suffix after an
  interpolation fails when it ends in a daisyUI colour name (`"text-\#{tone}-content"`).
  HEEx comments are not emitted and are not read.

  Each hit is reported as `path:line token`.
  """
  use ExUnit.Case, async: true

  alias HomelabWeb.DaisyClasses

  @lib Path.expand("../../lib/homelab_web", __DIR__)
  @repo Path.expand("../..", __DIR__)

  @special_forms ~w(== != === !== < > <= >= ! not in is_nil is_binary is_atom is_list is_map
                   __aliases__ ^ . = -> :: __MODULE__ __CALLER__ __ENV__ __DIR__ super
                   quote unquote raise reraise throw sigil_H sigil_r sigil_s sigil_c)a

  @collection_modules [Map, Keyword, Enum, Access, List]

  @js_class_functions [:add_class, :remove_class, :toggle_class, :transition]

  # Stands in for an interpolation when HTML built in an Elixir string is read as a template.
  @dyn <<0>>

  describe "the app" do
    test "emits no daisyUI class from any file under lib/homelab_web" do
      files =
        Path.wildcard(Path.join(@lib, "**/*.{ex,heex}"))
        |> Enum.map(&{Path.relative_to(&1, @repo), File.read!(&1)})

      assert length(files) > 50, "expected the app's source files under #{@lib}"

      hits = scan(files)

      assert hits == [],
             "daisyUI classes found:\n" <> Enum.map_join(hits, "\n", &format_hit/1)
    end
  end

  describe "the scanner" do
    test "finds a static class in a template attribute" do
      assert hits_for("""
             <div id="a" class="hl-row btn">x</div>
             """) == [{"fixture.ex", 7, "btn"}]
    end

    test "finds classes in class lists and their branches" do
      assert hits_for("""
             <div class={["hl-row", @open && "modal-open"]}></div>
             <div class={if(@ok, do: "hl-ok", else: "badge badge-error")}></div>
             <div class={[@a || "text-base-content/70"]}></div>
             """) == [
               {"fixture.ex", 7, "modal-open"},
               {"fixture.ex", 8, "badge"},
               {"fixture.ex", 8, "badge-error"},
               {"fixture.ex", 9, "text-base-content/70"}
             ]
    end

    test "finds a daisyUI prefix before an interpolation or a concatenation" do
      assert hits_for("""
             <span class={"badge-\#{@tone}"}></span>
             <span class={"hl-btn btn-" <> @size}></span>
             <span class={"text-\#{@tone}-content"}></span>
             <span class={"hl-ink-\#{@tone}"}></span>
             """) == [
               {"fixture.ex", 7, "badge-…"},
               {"fixture.ex", 8, "btn-…"},
               {"fixture.ex", 9, "…-content"}
             ]
    end

    test "follows helper functions, module attributes and attr defaults" do
      source = """
      defmodule Fixture do
        use Phoenix.Component

        @tones %{"ok" => "hl-success", "bad" => "alert-error"}

        attr :size, :string, default: "btn-sm"

        def thing(assigns) do
          ~H\"\"\"
          <div class={[tone(@tone), @size]}></div>
          \"\"\"
        end

        defp tone(name), do: Map.fetch!(@tones, name)
      end
      """

      assert scan([{"fixture.ex", source}]) == [
               {"fixture.ex", 4, "alert-error"},
               {"fixture.ex", 6, "btn-sm"}
             ]
    end

    test "follows a component attribute into the component's class" do
      component = """
      defmodule Fixture.Button do
        use Phoenix.Component

        attr :size, :string, default: nil

        def thing(assigns) do
          ~H\"\"\"
          <button class={["hl-btn", @size]}></button>
          \"\"\"
        end
      end
      """

      caller = """
      defmodule Fixture.Page do
        use Phoenix.Component

        def page(assigns) do
          ~H\"\"\"
          <Fixture.Button.thing size="btn-xs" />
          <.thing size="hl-btn-sm" />
          \"\"\"
        end
      end
      """

      assert scan([{"button.ex", component}, {"page.ex", caller}]) == [
               {"page.ex", 6, "btn-xs"}
             ]
    end

    test "finds class keywords, JS class commands and HTML strings in Elixir code" do
      source = """
      defmodule Fixture do
        alias Phoenix.LiveView.JS

        def open(js), do: JS.add_class(js, "modal-open", to: "#x")
        def link_opts, do: [class: "link link-hover"]
        def hide, do: JS.hide(transition: {"ease-in", "loading", "opacity-0"})
        def html, do: "<span class=\\"kbd\\">x</span>"
        def page(x), do: "<main class=\\"card\\"><i class=\\"hl-dot badge-\#{x}\\"></i></main>"
      end
      """

      assert scan([{"fixture.ex", source}]) == [
               {"fixture.ex", 4, "modal-open"},
               {"fixture.ex", 5, "link"},
               {"fixture.ex", 5, "link-hover"},
               {"fixture.ex", 6, "loading"},
               {"fixture.ex", 7, "kbd"},
               {"fixture.ex", 8, "badge-…"},
               {"fixture.ex", 8, "card"}
             ]
    end

    test "ignores HEEx comments, text and hl- classes" do
      assert hits_for("""
             <%!-- <div class="btn"></div> --%>
             <p class="hl-btn hl-btn-secondary">label table badge</p>
             """) == []
    end

    test "fails loudly on a class expression it cannot parse" do
      assert [{"fixture.ex", 7, "unparseable class expression: " <> _}] =
               hits_for("""
               <div class={["a" <>]}></div>
               """)
    end
  end

  defp hits_for(template) do
    indented = template |> String.split("\n") |> Enum.map_join("\n", &("      " <> &1))

    source = """
    defmodule Fixture do
      use Phoenix.Component
      alias Phoenix.LiveView.JS

      def thing(assigns) do
        ~H\"\"\"
    #{indented}
        \"\"\"
      end
    end
    """

    scan([{"fixture.ex", source}])
  end

  defp format_hit({path, line, token}), do: "#{path}:#{line} #{token}"

  ## Scanning

  defp scan(files) do
    index = build_index(files)
    feeds = class_feeding_assigns(index)
    ctx_base = %{index: index, feeds: feeds}

    template_hits =
      Enum.flat_map(index.templates, fn template ->
        template_hits(template, ctx_base)
      end)

    code_hits =
      Enum.flat_map(index.modules, fn {module, info} ->
        code_hits(info.body, code_ctx(ctx_base, module, info.path, 1))
      end)

    (template_hits ++ code_hits)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp code_ctx(ctx_base, module, path, line) do
    Map.merge(ctx_base, %{
      module: module,
      fun: nil,
      path: path,
      line: line,
      mode: :code,
      env: %{}
    })
  end

  defp template_ctx(ctx_base, template) do
    Map.merge(ctx_base, %{
      module: template.module,
      fun: template.fun,
      path: template.path,
      line: template.line,
      mode: :template,
      env: %{}
    })
  end

  ## The index: modules, their functions, attrs, module attributes, aliases and templates

  defp build_index(files) do
    acc = %{modules: %{}, templates: [], by_name: %{}}

    Enum.reduce(files, acc, fn {path, source}, acc ->
      if String.ends_with?(path, ".heex") do
        name = path |> Path.basename() |> String.split(".") |> hd() |> String.to_atom()
        template = %{path: path, module: nil, fun: name, line: 1, source: source}
        %{acc | templates: [template | acc.templates]}
      else
        ast = Code.string_to_quoted!(source, columns: true, token_metadata: true, file: path)
        index_modules(ast, path, nil, acc)
      end
    end)
    |> then(fn acc -> %{acc | templates: Enum.reverse(acc.templates)} end)
  end

  defp index_modules(ast, path, parent, acc) do
    {_ast, acc} =
      Macro.prewalk(ast, acc, fn
        {:defmodule, _meta, [name_ast, [do: body]]}, acc ->
          module = module_name(name_ast, parent)
          acc = index_module(module, body, path, acc)
          {:ok, acc}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp module_name({:__aliases__, _, parts}, nil), do: Module.concat(parts)
  defp module_name({:__aliases__, _, parts}, parent), do: Module.concat([parent | parts])
  defp module_name(atom, _parent) when is_atom(atom), do: atom

  defp index_module(module, body, path, acc) do
    statements = block(body)

    info = %{
      path: path,
      body: body,
      aliases: %{},
      attributes: %{},
      defs: %{},
      component_attrs: %{},
      assigned: %{}
    }

    {info, _pending} =
      Enum.reduce(statements, {info, []}, fn statement, {info, pending} ->
        index_statement(statement, module, info, pending)
      end)

    templates =
      for {fun, clauses} <- info.defs,
          clause <- clauses,
          {template, line} <- sigils(clause.body) do
        %{path: path, module: module, fun: fun, line: line, source: template}
      end

    by_name =
      Enum.reduce(Map.keys(info.defs), acc.by_name, fn fun, by_name ->
        Map.update(by_name, fun, [module], &[module | &1])
      end)

    acc = %{
      acc
      | modules: Map.put(acc.modules, module, info),
        templates: Enum.reverse(templates) ++ acc.templates,
        by_name: by_name
    }

    Enum.reduce(statements, acc, fn
      {:defmodule, _, _} = nested, acc -> index_modules(nested, path, module, acc)
      _other, acc -> acc
    end)
  end

  defp index_statement({:alias, _, [target | opts]}, module, info, pending) do
    aliases =
      case {target, opts} do
        {{{:., _, [base, :{}]}, _, children}, _} ->
          base_module = expand_alias(base, module, info.aliases)

          Enum.reduce(children, info.aliases, fn {:__aliases__, _, parts}, aliases ->
            Map.put(aliases, List.last(parts), Module.concat([base_module | parts]))
          end)

        {{:__aliases__, _, parts} = alias_ast, [[as: {:__aliases__, _, [as]}]]} ->
          Map.put(info.aliases, as, expand_alias(alias_ast, module, info.aliases))
          |> Map.put(List.last(parts), expand_alias(alias_ast, module, info.aliases))

        {{:__aliases__, _, parts} = alias_ast, _} ->
          Map.put(info.aliases, List.last(parts), expand_alias(alias_ast, module, info.aliases))

        _other ->
          info.aliases
      end

    {%{info | aliases: aliases}, pending}
  end

  defp index_statement({:@, meta, [{name, _, [value]}]}, _module, info, pending)
       when is_atom(name) and name not in [:doc, :moduledoc, :impl, :spec, :type, :typedoc] do
    entry = {value, meta[:line]}
    {%{info | attributes: Map.update(info.attributes, name, [entry], &[entry | &1])}, pending}
  end

  defp index_statement({:attr, meta, [name, _type | rest]}, _module, info, pending)
       when is_atom(name) do
    opts = List.first(rest, [])
    {info, [{name, opts, meta[:line]} | pending]}
  end

  defp index_statement({kind, meta, [head, body]}, _module, info, pending)
       when kind in [:def, :defp] do
    {fun, args} = def_head(head)

    clause = %{
      body: Keyword.get(body, :do),
      line: meta[:line],
      arity: length(args || [])
    }

    defs = Map.update(info.defs, fun, [clause], &(&1 ++ [clause]))

    component_attrs =
      Enum.reduce(pending, info.component_attrs, fn {name, opts, line}, attrs ->
        Map.update(attrs, fun, %{name => {opts, line}}, &Map.put(&1, name, {opts, line}))
      end)

    assigned =
      Enum.reduce(assign_calls(clause.body), info.assigned, fn {name, value, line}, assigned ->
        entry = {value, line}
        Map.update(assigned, {fun, name}, [entry], &[entry | &1])
      end)

    {%{info | defs: defs, component_attrs: component_attrs, assigned: assigned}, []}
  end

  defp index_statement(_statement, _module, info, pending), do: {info, pending}

  defp def_head({:when, _, [call, _guard]}), do: def_head(call)
  defp def_head({fun, _, args}) when is_atom(fun), do: {fun, args}

  defp block({:__block__, _, statements}), do: statements
  defp block(statement), do: [statement]

  defp sigils(body) do
    {_ast, found} =
      Macro.prewalk(body, [], fn
        {:sigil_H, meta, [{:<<>>, _, [template]}, _mods]} = node, found
        when is_binary(template) ->
          start = if meta[:delimiter] == ~s("""), do: meta[:line] + 1, else: meta[:line]
          {node, [{template, start} | found]}

        node, found ->
          {node, found}
      end)

    Enum.reverse(found)
  end

  # `assign(assigns, :name, value)`, `assign(assigns, name: value)`, `assign_new(assigns, :name,
  # fn -> value end)` and `Map.put(assigns, :name, value)`, in direct or piped form.
  defp assign_calls(body) do
    {_ast, found} =
      body
      |> unpipe_all()
      |> Macro.prewalk([], fn node, found ->
        {node, assign_call(node) ++ found}
      end)

    found
  end

  defp assign_call({fun, meta, [_assigns, name, value]})
       when fun in [:assign, :assign_new] and is_atom(name),
       do: [{name, value, meta[:line]}]

  defp assign_call({:assign, meta, [_assigns, pairs]}) when is_list(pairs) do
    for {name, value} <- pairs, is_atom(name), do: {name, value, meta[:line]}
  end

  defp assign_call({{:., _, [{:__aliases__, _, [:Map]}, :put]}, meta, [_map, name, value]})
       when is_atom(name),
       do: [{name, value, meta[:line]}]

  defp assign_call(_node), do: []

  defp unpipe_all(ast) do
    Macro.prewalk(ast, fn
      {:|>, _, [left, {fun, meta, args}]} when is_list(args) -> {fun, meta, [left | args]}
      node -> node
    end)
  end

  defp expand_alias({:__aliases__, _, [{:__MODULE__, _, _} | rest]}, module, _aliases),
    do: Module.concat([module | rest])

  defp expand_alias({:__aliases__, _, [head | rest]}, _module, aliases) do
    case Map.fetch(aliases, head) do
      {:ok, full} -> Module.concat([full | rest])
      :error -> Module.concat([head | rest])
    end
  end

  defp expand_alias({:__MODULE__, _, _}, module, _aliases), do: module
  defp expand_alias(atom, _module, _aliases) when is_atom(atom), do: atom
  defp expand_alias(_other, _module, _aliases), do: nil

  ## Components whose attributes reach a class

  # For each component name, the assigns its class expressions read. A component that passes
  # its own assign on to another component's class-feeding attribute feeds that assign too,
  # so the sets are grown until they stop changing.
  defp class_feeding_assigns(index) do
    grow_feeds(index, %{})
  end

  defp grow_feeds(index, feeds) do
    grown = Enum.reduce(index.templates, feeds, &template_feeds/2)
    if grown == feeds, do: feeds, else: grow_feeds(index, grown)
  end

  defp template_feeds(template, feeds) do
    for tag <- tags(template.source),
        attr <- tag.attrs,
        class_attr?(tag, attr, feeds),
        reduce: feeds do
      feeds ->
        refs = assign_refs(attr.value)
        Map.update(feeds, template.fun, refs, &MapSet.union(&1, refs))
    end
  end

  defp assign_refs({:expr, code}) do
    case Code.string_to_quoted(code) do
      {:ok, ast} -> ast_assign_refs(ast)
      {:error, _} -> MapSet.new()
    end
  end

  defp assign_refs(_value), do: MapSet.new()

  defp ast_assign_refs(ast) do
    {_ast, refs} =
      Macro.prewalk(ast, MapSet.new(), fn node, refs ->
        {node, add_ref(refs, assign_ref(node))}
      end)

    refs
  end

  defp add_ref(refs, nil), do: refs
  defp add_ref(refs, name), do: MapSet.put(refs, name)

  defp assign_ref({:@, _, [{name, _, context}]}) when is_atom(name) and is_atom(context),
    do: name

  defp assign_ref({{:., _, [{:assigns, _, context}, name]}, _, []})
       when is_atom(context) and is_atom(name),
       do: name

  defp assign_ref({{:., _, [Access, :get]}, _, [{:assigns, _, context}, name]})
       when is_atom(context) and is_atom(name),
       do: name

  defp assign_ref(_node), do: nil

  defp class_attr?(tag, attr, feeds) do
    attr.name == "class" or String.ends_with?(attr.name, "_class") or
      (tag.component != nil and
         MapSet.member?(Map.get(feeds, tag.component, MapSet.new()), safe_atom(attr.name)))
  end

  defp safe_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  ## Templates

  defp template_hits(template, ctx_base) do
    ctx = template_ctx(ctx_base, template)

    template.source
    |> tags()
    |> Enum.flat_map(fn tag ->
      Enum.flat_map(tag.attrs, fn attr ->
        line = template.line + attr.line_offset
        attr_hits(tag, attr, %{ctx | line: line})
      end)
    end)
  end

  # A non-class attribute is still read for JS class commands and `class:` keywords in its
  # expression.
  defp attr_hits(tag, attr, ctx) do
    value_hits(attr.value, class_attr?(tag, attr, ctx.feeds), ctx)
  end

  defp value_hits({:string, text}, true, ctx) do
    parts = text |> String.split(@dyn) |> Enum.intersperse(:dyn)
    candidate_hits([{parts, ctx.path, ctx.line}])
  end

  defp value_hits({:unterminated, text}, true, ctx),
    do: [{ctx.path, ctx.line, "unterminated class attribute: " <> text}]

  defp value_hits({:expr, code}, class?, ctx) do
    case Code.string_to_quoted(code, line: ctx.line, columns: true) do
      {:ok, ast} -> expr_hits(ast, class?, ctx)
      {:error, _} when class? -> [{ctx.path, ctx.line, "unparseable class expression: " <> code}]
      {:error, _} -> []
    end
  end

  defp value_hits(_value, _class?, _ctx), do: []

  defp expr_hits(ast, true, ctx),
    do: candidate_hits(eval(ast, ctx, MapSet.new())) ++ expr_hits(ast, false, ctx)

  defp expr_hits(ast, false, ctx), do: code_hits(ast, %{ctx | mode: :template})

  # Every tag in a template, with its attributes. HEEx comments are blanked out first,
  # keeping their newlines so line numbers stay right.
  defp tags(source) do
    source = blank_comments(source)

    ~r/<([.:]?[A-Za-z][\w.:-]*)/
    |> Regex.scan(source, return: :index)
    |> Enum.map(fn [{start, length}, {name_start, name_length}] ->
      name = binary_part(source, name_start, name_length)
      rest = binary_part(source, start + length, byte_size(source) - start - length)
      attrs = parse_attrs(rest, 0, [])

      line_offset =
        source |> binary_part(0, start) |> :binary.matches("\n") |> length()

      %{
        name: name,
        component: component_name(name),
        attrs:
          Enum.map(attrs, fn attr ->
            %{attr | line_offset: line_offset + attr.line_offset}
          end)
      }
    end)
  end

  defp blank_comments(source) do
    Regex.replace(~r/<%!--.*?--%>|<!--.*?-->/s, source, fn comment ->
      String.replace(comment, ~r/[^\n]/, " ")
    end)
  end

  defp component_name("." <> name), do: String.to_atom(name)

  defp component_name(name) do
    if name =~ ~r/^[A-Z]/ and String.contains?(name, ".") do
      name |> String.split(".") |> List.last() |> String.to_atom()
    end
  end

  defp parse_attrs("", _offset, attrs), do: Enum.reverse(attrs)
  defp parse_attrs("/>" <> _, _offset, attrs), do: Enum.reverse(attrs)
  defp parse_attrs(">" <> _, _offset, attrs), do: Enum.reverse(attrs)
  defp parse_attrs("\n" <> tail, offset, attrs), do: parse_attrs(tail, offset + 1, attrs)

  defp parse_attrs(<<char, tail::binary>>, offset, attrs) when char in [?\s, ?\t, ?\r],
    do: parse_attrs(tail, offset, attrs)

  defp parse_attrs("{" <> _ = rest, offset, attrs) do
    {code, tail} = take_braced(rest)
    parse_attrs(tail, offset + newlines(code), attrs)
  end

  defp parse_attrs(rest, offset, attrs) do
    case Regex.run(~r/^[^\s=\/>{}"']+/, rest) do
      [name] ->
        tail = binary_part(rest, byte_size(name), byte_size(rest) - byte_size(name))
        {value, tail, consumed} = attr_value(tail)
        attr = %{name: name, value: value, line_offset: offset}
        parse_attrs(tail, offset + newlines(consumed), [attr | attrs])

      nil ->
        <<_char::utf8, tail::binary>> = rest
        parse_attrs(tail, offset, attrs)
    end
  end

  defp attr_value(rest) do
    trimmed = String.trim_leading(rest, " ")

    case trimmed do
      "=" <> after_equals ->
        after_equals = String.trim_leading(after_equals, " ")

        case after_equals do
          "\"" <> body ->
            quoted(body, "\"")

          "'" <> body ->
            quoted(body, "'")

          "{" <> _ ->
            {code, tail} = take_braced(after_equals)
            {{:expr, String.slice(code, 1..-2//1)}, tail, code}

          _ ->
            {nil, after_equals, ""}
        end

      _ ->
        {nil, rest, ""}
    end
  end

  defp quoted(body, quote) do
    case String.split(body, quote, parts: 2) do
      [text, tail] -> {{:string, text}, tail, text}
      [text] -> {{:unterminated, text}, "", text}
    end
  end

  # The `{...}` at the head of `rest`, braces balanced, and what follows it.
  defp take_braced(rest), do: take_braced(rest, 0, 0)

  defp take_braced(rest, position, _depth) when position >= byte_size(rest),
    do: {rest, ""}

  defp take_braced(rest, position, depth) do
    case :binary.at(rest, position) do
      ?{ ->
        take_braced(rest, position + 1, depth + 1)

      ?} when depth == 1 ->
        {binary_part(rest, 0, position + 1),
         binary_part(rest, position + 1, byte_size(rest) - position - 1)}

      ?} ->
        take_braced(rest, position + 1, depth - 1)

      _ ->
        take_braced(rest, position + 1, depth)
    end
  end

  defp newlines(text), do: text |> :binary.matches("\n") |> length()

  ## Elixir code: class keywords, JS class commands and HTML in strings

  defp code_hits(ast, ctx), do: ast |> unpipe_all() |> walk_code(ctx)

  # Templates are read as templates, docs are not emitted, and a nested module is scanned on
  # its own with its own aliases.
  defp walk_code({:sigil_H, _, _}, _ctx), do: []
  defp walk_code({:defmodule, _, _}, _ctx), do: []
  defp walk_code({:@, _, [{doc, _, _}]}, _ctx) when doc in [:doc, :moduledoc], do: []

  # An interpolated string that holds HTML is read whole, each interpolation standing in as a
  # dynamic piece, so a class value split by an interpolation is still one value.
  defp walk_code({:<<>>, meta, parts} = node, ctx) do
    ctx = %{ctx | line: line_of(node) || ctx.line}
    interpolations = parts |> Enum.reject(&is_binary/1) |> Enum.flat_map(&walk_code(&1, ctx))

    if Enum.any?(parts, &html_with_class?/1) do
      text = Enum.map_join(parts, &static_or_dyn/1)
      line = if meta[:delimiter] == ~s("""), do: meta[:line] + 1, else: meta[:line]
      template = %{path: ctx.path, module: ctx.module, fun: nil, line: line, source: text}
      template_hits(template, ctx) ++ interpolations
    else
      interpolations
    end
  end

  defp walk_code(node, ctx) do
    ctx = %{ctx | line: line_of(node) || ctx.line}
    code_node_hits(node, ctx) ++ Enum.flat_map(children(node), &walk_code(&1, ctx))
  end

  defp html_with_class?(part), do: is_binary(part) and String.contains?(part, "class=")

  defp static_or_dyn(part) when is_binary(part), do: part
  defp static_or_dyn(_part), do: @dyn

  defp children({form, meta, args}) when is_list(meta) and is_list(args), do: [form | args]
  defp children({form, meta, _context}) when is_list(meta), do: [form]
  defp children({left, right}), do: [left, right]
  defp children(list) when is_list(list), do: list
  defp children(_leaf), do: []

  defp code_node_hits({key, value}, ctx) when is_atom(key) do
    if class_key?(key), do: candidate_hits(eval(value, ctx, MapSet.new())), else: []
  end

  defp code_node_hits({{:., _, [module_ast, fun]}, _meta, args}, ctx)
       when fun in @js_class_functions do
    if expand_alias(module_ast, ctx.module, aliases(ctx)) in [JS, Phoenix.LiveView.JS] do
      args
      |> Enum.reject(&keyword?/1)
      |> Enum.flat_map(&eval(&1, ctx, MapSet.new()))
      |> candidate_hits()
    else
      []
    end
  end

  defp code_node_hits(text, ctx) when is_binary(text) do
    if String.contains?(text, "class=") do
      template = %{path: ctx.path, module: ctx.module, fun: nil, line: ctx.line, source: text}
      template_hits(template, ctx)
    else
      []
    end
  end

  defp code_node_hits(_node, _ctx), do: []

  defp class_key?(key) do
    key in [:class, :transition] or String.ends_with?(Atom.to_string(key), "_class")
  end

  defp keyword?([{key, _} | _]) when is_atom(key), do: true
  defp keyword?(_other), do: false

  defp line_of({_, meta, _}) when is_list(meta), do: meta[:line]
  defp line_of(_node), do: nil

  defp aliases(%{module: module, index: index}) do
    case Map.fetch(index.modules, module) do
      {:ok, info} -> info.aliases
      :error -> %{}
    end
  end

  ## Evaluating a class expression to the strings it can produce
  #
  # Each candidate is `{parts, path, line}`: `parts` is the string with every dynamic piece
  # replaced by `:dyn`.

  defp eval(text, ctx, _seen) when is_binary(text), do: [{[text], ctx.path, ctx.line}]

  defp eval(list, ctx, seen) when is_list(list), do: Enum.flat_map(list, &eval(&1, ctx, seen))

  defp eval({left, right}, ctx, seen), do: eval(left, ctx, seen) ++ eval(right, ctx, seen)

  defp eval({:{}, _, elements}, ctx, seen), do: eval(elements, ctx, seen)

  defp eval({:<<>>, meta, parts}, ctx, _seen) do
    parts = Enum.map(parts, fn part -> if is_binary(part), do: part, else: :dyn end)
    [{parts, ctx.path, meta[:line] || ctx.line}]
  end

  defp eval({sigil, meta, [{:<<>>, _, [text]}, _mods]}, ctx, _seen)
       when sigil in [:sigil_w, :sigil_s, :sigil_S] and is_binary(text),
       do: [{[text], ctx.path, meta[:line] || ctx.line}]

  defp eval({:<>, meta, [left, right]}, ctx, seen) do
    ctx = at(ctx, meta)

    for {left_parts, path, line} <- concat_operand(left, ctx, seen),
        {right_parts, _path, _line} <- concat_operand(right, ctx, seen) do
      {left_parts ++ right_parts, path, line}
    end
  end

  defp eval({op, meta, [_condition, value]}, ctx, seen) when op in [:&&, :and],
    do: eval(value, at(ctx, meta), seen)

  defp eval({op, meta, [left, right]}, ctx, seen) when op in [:||, :or] do
    ctx = at(ctx, meta)
    eval(left, ctx, seen) ++ eval(right, ctx, seen)
  end

  defp eval({op, meta, [_condition, branches]}, ctx, seen) when op in [:if, :unless] do
    ctx = at(ctx, meta)
    eval(Keyword.get(branches, :do), ctx, seen) ++ eval(Keyword.get(branches, :else), ctx, seen)
  end

  defp eval({op, meta, args}, ctx, seen) when op in [:case, :cond, :with, :for, :receive] do
    ctx = at(ctx, meta)
    branches = List.last(args)

    [:do, :else]
    |> Enum.flat_map(fn key -> List.wrap(Keyword.get(branches, key)) end)
    |> Enum.flat_map(fn
      {:->, clause_meta, [_patterns, body]} -> eval(body, at(ctx, clause_meta), seen)
      body -> eval(body, ctx, seen)
    end)
  end

  defp eval({:fn, meta, clauses}, ctx, seen) do
    Enum.flat_map(clauses, fn {:->, _, [_args, body]} -> eval(body, at(ctx, meta), seen) end)
  end

  defp eval({:__block__, _meta, statements}, ctx, seen) do
    {env, last} =
      Enum.reduce(statements, {ctx.env, nil}, fn
        {:=, _, [{var, _, context}, value]}, {env, _last}
        when is_atom(var) and is_atom(context) ->
          {Map.put(env, var, value), nil}

        statement, {env, _last} ->
          {env, statement}
      end)

    eval(last, %{ctx | env: env}, seen)
  end

  defp eval({:=, meta, [_pattern, value]}, ctx, seen), do: eval(value, at(ctx, meta), seen)

  defp eval({:%{}, meta, pairs}, ctx, seen),
    do: Enum.flat_map(pairs, fn {_key, value} -> eval(value, at(ctx, meta), seen) end)

  defp eval({:|>, _, [left, {fun, meta, args}]}, ctx, seen) when is_list(args),
    do: eval({fun, meta, [left | args]}, ctx, seen)

  defp eval({:@, meta, [{name, _, context}]}, ctx, seen)
       when is_atom(name) and is_atom(context) do
    ctx = at(ctx, meta)

    case ctx.mode do
      :template -> assign_candidates(name, ctx, seen)
      :code -> module_attribute_candidates(name, ctx, seen)
    end
  end

  defp eval({{:., _, [{:assigns, _, context}, name]}, meta, []}, ctx, seen)
       when is_atom(context) and is_atom(name),
       do: assign_candidates(name, at(ctx, meta), seen)

  defp eval({{:., _, [Access, :get]}, meta, [{:assigns, _, context}, name | _]}, ctx, seen)
       when is_atom(context) and is_atom(name),
       do: assign_candidates(name, at(ctx, meta), seen)

  defp eval({{:., _, [Access, :get]}, meta, args}, ctx, seen),
    do: eval(args, at(ctx, meta), seen)

  defp eval({{:., _, [module_ast, fun]}, meta, args}, ctx, seen) when is_atom(fun) do
    ctx = at(ctx, meta)

    case expand_alias(module_ast, ctx.module, aliases(ctx)) do
      nil ->
        []

      module when module in @collection_modules ->
        eval(args, ctx, seen)

      module ->
        if function_defined?(ctx.index, module, fun),
          do: function_candidates(module, fun, ctx, seen),
          else: []
    end
  end

  defp eval({var, _meta, context}, ctx, seen) when is_atom(var) and is_atom(context) do
    case Map.fetch(ctx.env, var) do
      {:ok, value} -> eval(value, %{ctx | env: Map.delete(ctx.env, var)}, seen)
      :error -> []
    end
  end

  defp eval({fun, meta, args}, ctx, seen)
       when is_atom(fun) and is_list(args) and fun not in @special_forms do
    ctx = at(ctx, meta)

    modules =
      if ctx.module && function_defined?(ctx.index, ctx.module, fun),
        do: [ctx.module],
        else: Map.get(ctx.index.by_name, fun, [])

    Enum.flat_map(modules, &function_candidates(&1, fun, ctx, seen))
  end

  defp eval(_other, _ctx, _seen), do: []

  defp at(ctx, meta) when is_list(meta) do
    case meta[:line] do
      nil -> ctx
      line -> %{ctx | line: line}
    end
  end

  # An operand of `<>`: what it evaluates to, or one dynamic piece when that is unknown.
  defp concat_operand(ast, ctx, seen) do
    case eval(ast, ctx, seen) do
      [] -> [{[:dyn], ctx.path, ctx.line}]
      candidates -> candidates
    end
  end

  defp function_defined?(index, module, fun) do
    case Map.fetch(index.modules, module) do
      {:ok, info} -> Map.has_key?(info.defs, fun)
      :error -> false
    end
  end

  defp function_candidates(module, fun, ctx, seen) do
    key = {module, fun}

    if MapSet.member?(seen, key) do
      []
    else
      info = Map.fetch!(ctx.index.modules, module)
      seen = MapSet.put(seen, key)

      Enum.flat_map(Map.fetch!(info.defs, fun), fn clause ->
        clause_ctx = %{
          ctx
          | module: module,
            fun: fun,
            path: info.path,
            line: clause.line,
            mode: :code,
            env: %{}
        }

        eval(clause.body, clause_ctx, seen)
      end)
    end
  end

  defp module_attribute_candidates(name, ctx, seen) do
    with module when not is_nil(module) <- ctx.module,
         {:ok, info} <- Map.fetch(ctx.index.modules, module),
         {:ok, entries} <- Map.fetch(info.attributes, name) do
      Enum.flat_map(entries, fn {value, line} -> eval(value, %{ctx | line: line}, seen) end)
    else
      _ -> []
    end
  end

  # What an assign used in a class can hold, as far as the component itself decides it: its
  # attr's `default:` and `values:`, and any `assign` in the component's body. Values passed
  # in at a call site are checked at that call site.
  defp assign_candidates(name, ctx, seen) do
    with module when not is_nil(module) <- ctx.module,
         {:ok, info} <- Map.fetch(ctx.index.modules, module) do
      code_ctx = %{ctx | mode: :code, env: %{}}

      from_attr =
        case get_in(info.component_attrs, [Access.key(ctx.fun, %{}), Access.key(name)]) do
          {opts, line} when is_list(opts) ->
            attr_ctx = %{code_ctx | line: line}

            eval(Keyword.get(opts, :default), attr_ctx, seen) ++
              eval(Keyword.get(opts, :values), attr_ctx, seen)

          _ ->
            []
        end

      from_body =
        info.assigned
        |> Map.get({ctx.fun, name}, [])
        |> Enum.flat_map(fn {value, line} -> eval(value, %{code_ctx | line: line}, seen) end)

      from_attr ++ from_body
    else
      _ -> []
    end
  end

  ## Checking candidates

  defp candidate_hits(candidates) do
    Enum.flat_map(candidates, fn {parts, path, line} ->
      parts
      |> tokens()
      |> Enum.flat_map(fn token -> token_hit(token) end)
      |> Enum.map(&{path, line, &1})
    end)
  end

  # Splits a candidate into `{:token, t}`, `{:prefix, p}` (static text that runs into a
  # dynamic piece), `{:suffix, s}` (static text that a dynamic piece runs into), or nothing for
  # text between two dynamic pieces.
  defp tokens(parts) do
    parts = merge_static(parts)

    parts
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {:dyn, _i} ->
        []

      {text, i} ->
        words(text, i > 0 and Enum.at(parts, i - 1) == :dyn, Enum.at(parts, i + 1) == :dyn)
    end)
  end

  defp words(text, dyn_before?, dyn_after?) do
    words = String.split(text)
    last = length(words) - 1
    open_start? = dyn_before? and not String.match?(text, ~r/^\s/)
    open_end? = dyn_after? and not String.match?(text, ~r/\s$/)

    words
    |> Enum.with_index()
    |> Enum.flat_map(fn {word, j} ->
      word_kind(word, open_start? and j == 0, open_end? and j == last)
    end)
  end

  defp word_kind(word, false, false), do: [{:token, word}]
  defp word_kind(word, false, true), do: [{:prefix, word}]
  defp word_kind(word, true, false), do: [{:suffix, word}]
  defp word_kind(_word, true, true), do: []

  defp merge_static(parts) do
    parts
    |> Enum.chunk_by(&(&1 == :dyn))
    |> Enum.flat_map(fn
      [:dyn | _] -> [:dyn]
      texts -> [Enum.join(texts)]
    end)
  end

  defp token_hit({:token, token}) do
    if DaisyClasses.daisy?(token), do: [token], else: []
  end

  defp token_hit({:prefix, prefix}) do
    name = String.trim_trailing(prefix, "-")
    if name != "" and DaisyClasses.daisy?(name), do: [prefix <> "…"], else: []
  end

  # A suffix such as `-content` completes a utility whose colour is interpolated; it is checked
  # as the utility `text-x<suffix>`, which `daisy?/1` reports when the suffix ends in a daisyUI
  # colour name.
  defp token_hit({:suffix, "-" <> _ = suffix}) do
    if DaisyClasses.daisy?("text-x" <> suffix), do: ["…" <> suffix], else: []
  end

  defp token_hit({:suffix, _suffix}), do: []
end

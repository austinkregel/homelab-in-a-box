defmodule HomelabWeb.LocalTime do
  @moduledoc """
  Times in the viewer's own time zone.

  The server keeps and computes every time in UTC and has no time-zone database, so the
  browser does the conversion: `local_time/1` renders a `<time>` carrying the UTC instant,
  and its hook rewrites the text with `Intl.DateTimeFormat` in the browser's zone.
  Until the hook runs (and wherever JavaScript doesn't), the text is the UTC time,
  labelled UTC.

  `utc_time_input/1` is the other direction: the operator picks a time of day in their
  own zone, and the form submits it as UTC.
  """
  use Phoenix.Component

  @formats ~w(datetime numeric short day time)

  @doc """
  A UTC instant, shown in the viewer's time zone.

    * `datetime` - date and time, such as "Dec 18, 2026, 4:00 AM"
    * `numeric` - date and time in digits, such as "12/18/2026, 04:00 AM"
    * `short` - month, day and time, such as "Dec 18, 04:00"
    * `day` - month and day, such as "Dec 18"
    * `time` - the time of day alone, such as "4:00 AM"

  `at` nil renders `—`.
  """
  attr :id, :string, required: true
  attr :at, DateTime, default: nil
  attr :format, :string, default: "datetime", values: @formats
  attr :rest, :global

  def local_time(%{at: nil} = assigns) do
    ~H"""
    <span id={@id} {@rest}>—</span>
    """
  end

  def local_time(assigns) do
    assigns =
      assign(assigns,
        iso: assigns.at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601(),
        utc_text: utc_text(assigns.at, assigns.format)
      )

    ~H"""
    <time
      id={@id}
      datetime={@iso}
      title={@utc_text}
      data-at={@iso}
      data-utc-text={@utc_text}
      data-format={@format}
      phx-hook=".LocalTime"
      phx-update="ignore"
      {@rest}
    >
      {@utc_text}
    </time>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".LocalTime">
      // The element is phx-update="ignore", so its text is this hook's alone. Of its
      // attributes a patch updates the `data-` ones, then calls `updated`.
      const FORMATS = {
        datetime: {dateStyle: "medium", timeStyle: "short"},
        numeric: {year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit"},
        short: {month: "short", day: "numeric", hour: "2-digit", minute: "2-digit"},
        day: {month: "short", day: "numeric"},
        time: {timeStyle: "short"},
      }

      export default {
        mounted() { this.render() },
        updated() { this.render() },
        render() {
          const {at, utcText, format} = this.el.dataset
          this.el.dateTime = at
          this.el.title = utcText
          this.el.textContent = new Intl.DateTimeFormat(undefined, FORMATS[format]).format(new Date(at))
        }
      }
    </script>
    """
  end

  defp utc_text(at, "datetime"), do: Calendar.strftime(at, "%b %d, %Y %H:%M UTC")
  defp utc_text(at, "numeric"), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  defp utc_text(at, "short"), do: Calendar.strftime(at, "%b %-d, %H:%M UTC")
  defp utc_text(at, "day"), do: Calendar.strftime(at, "%b %-d UTC")
  defp utc_text(at, "time"), do: Calendar.strftime(at, "%H:%M UTC")

  @doc """
  A time-of-day picker in the viewer's time zone whose form value is UTC.

  The visible `<input type="time">` has no name; the hidden input `field` names carries
  the UTC `HH:MM` the form submits. The hook shows the hidden value in local time and
  writes each local pick back as UTC, converting on today's date.
  """
  attr :id, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true, doc: "the visible input's accessible name"

  def utc_time_input(assigns) do
    ~H"""
    <span
      id={@id}
      phx-hook=".UtcTimeInput"
      phx-update="ignore"
      data-utc={@field.value}
      class="contents"
    >
      <input
        type="time"
        id={"#{@id}-local"}
        value={@field.value}
        aria-label={@label}
        class="hl-input hl-mono"
      />
      <input type="hidden" id={@field.id} name={@field.name} value={@field.value} />
    </span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".UtcTimeInput">
      // The inputs are phx-update="ignore", so a patch never resets what the viewer is
      // typing. The saved UTC value rides on `data-utc`, which a patch does update: when
      // it changes (a save, or a change made elsewhere) both inputs take it.
      const pad = (n) => String(n).padStart(2, "0")

      export default {
        mounted() {
          const local = this.el.querySelector('input[type="time"]')
          const utc = this.el.querySelector('input[type="hidden"]')
          this.sync()

          local.addEventListener("input", () => {
            if (!local.value) {
              utc.value = ""
              return
            }
            const [h, m] = local.value.split(":").map(Number)
            const at = new Date()
            at.setHours(h, m, 0, 0)
            utc.value = `${pad(at.getUTCHours())}:${pad(at.getUTCMinutes())}`
          })
        },
        updated() {
          if (this.el.dataset.utc !== this.saved) this.sync()
        },
        sync() {
          const local = this.el.querySelector('input[type="time"]')
          const utc = this.el.querySelector('input[type="hidden"]')
          this.saved = this.el.dataset.utc
          utc.value = this.saved

          if (this.saved) {
            const [h, m] = this.saved.split(":").map(Number)
            const at = new Date()
            at.setUTCHours(h, m, 0, 0)
            local.value = `${pad(at.getHours())}:${pad(at.getMinutes())}`
          } else {
            local.value = ""
          }
        }
      }
    </script>
    """
  end
end

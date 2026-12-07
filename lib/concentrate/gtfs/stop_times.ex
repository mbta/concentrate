defmodule Concentrate.GTFS.StopTimes do
  @moduledoc """
  Server which stores data related to GTFS stop times, keyed by trip ID and stop sequence.
  """
  use GenStage
  alias Concentrate.GTFS.Helpers
  require Logger
  import :binary, only: [copy: 1]
  @table __MODULE__

  # Arrival and departure are stored as an offset in seconds from noon local time, as per GTFS:
  # https://gtfs.org/schedule/reference/#field-types

  @type object_key :: {trip_id :: String.t(), stop_sequence :: non_neg_integer}
  @type object_value :: {
          stop_id :: String.t(),
          arrival_offset :: integer,
          departure_offset :: integer,
          time_zone_name :: String.t(),
          pick_up? :: boolean,
          drop_off? :: boolean
        }

  def start_link(opts) do
    GenStage.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Given a trip ID, stop sequence, and reference date, returns the scheduled arrival and departure
  times for the trip at the stop on the date, as Unix timestamps. (Assumes the given trip runs on
  the given date; this is not actually checked against the calendar.)
  """
  @spec arrival_departure(String.t(), non_neg_integer, :calendar.date()) ::
          {arrival_time :: non_neg_integer, departure_time :: non_neg_integer} | :unknown
  def arrival_departure(trip_id, stop_sequence, {_, _, _} = date)
      when is_binary(trip_id) and is_integer(stop_sequence) do
    case lookup({trip_id, stop_sequence}) do
      {_, arrival, departure, time_zone, _, _} ->
        {to_unix!(date, arrival, time_zone), to_unix!(date, departure, time_zone)}

      nil ->
        :unknown
    end
  end

  @doc "Returns whether riders can be picked up or dropped off for a given stop time."
  @spec pick_up_drop_off(String.t(), non_neg_integer) :: {boolean, boolean} | :unknown
  def pick_up_drop_off(trip_id, stop_sequence)
      when is_binary(trip_id) and is_integer(stop_sequence) do
    case lookup({trip_id, stop_sequence}) do
      {_, _, _, _, pick_up?, drop_off?} -> {pick_up?, drop_off?}
      nil -> :unknown
    end
  end

  @doc "Returns the stop ID for a stop time, identified by trip ID and stop sequence."
  @spec stop_id(String.t(), non_neg_integer) :: String.t() | :unknown
  def stop_id(trip_id, stop_sequence) when is_binary(trip_id) and is_integer(stop_sequence) do
    case lookup({trip_id, stop_sequence}) do
      {stop_id, _, _, _, _, _} -> stop_id
      nil -> :unknown
    end
  end

  @doc "Gets every stop that the GTFS static trip visits, ordered by sequence"
  @spec stops_for_trip(String.t()) :: list({integer(), String.t()})
  def stops_for_trip(trip_id) do
    case select_stops_for_trip(trip_id) do
      [[stops | _] | _] ->
        Enum.map(stops, fn {stop_sequence, stop_id, _arrival, _departure, _time_zone} ->
          {stop_sequence, stop_id}
        end)

      _ ->
        :unknown
    end
  end

  @doc """
  Gets every stop that the GTFS static trip visits, ordered by sequence and with
  arrival / departure times
  """
  @spec stops_for_trip_with_arrival_departure(String.t(), :calendar.date()) ::
          list({integer(), String.t(), integer(), integer()})
  def stops_for_trip_with_arrival_departure(trip_id, date) do
    case select_stops_for_trip(trip_id) do
      [[stops | _] | _] ->
        Enum.map(stops, fn {stop_sequence, stop_id, arrival, departure, time_zone} ->
          {stop_sequence, stop_id, to_unix!(date, arrival, time_zone),
           to_unix!(date, departure, time_zone)}
        end)

      _ ->
        :unknown
    end
  end

  @spec with_table_ref((:ets.table() -> result), integer()) :: result when result: term()
  defp with_table_ref(query, max_retries \\ 3) do
    table_ref = :persistent_term.get(@table, nil)
    Logger.info("got table_ref #{inspect(table_ref)}")

    if is_nil(table_ref) do
      # the peristent term is not initialized yet, this means that the GenStage
      # is still loading the initial GTFS data.
      GenStage.cast(__MODULE__, {:waiting_for_data, self()})

      receive do
        {:gtfs_stop_times_ready, table_ref} -> query.(table_ref)
      end
    else
      query.(table_ref)
    end
  rescue
    # This is raised when the table reference is not valid; this occurs if the
    # table has been deleted, which happens when new GTFS data is loaded. When
    # this happens, the new data should already be loaded, with the persistent
    # term pointing to the new table, so we can just retry.
    e in ArgumentError ->
      if max_retries > 1 do
        with_table_ref(query, max_retries - 1)
      else
        reraise e, __STACKTRACE__
      end
  end

  defp select_stops_for_trip(trip_id) do
    with_table_ref(fn table_ref -> :ets.match(table_ref, {trip_id, :"$1"}) end)
  end

  @spec lookup(object_key) :: object_value | nil
  defp lookup(key) do
    with_table_ref(fn table_ref -> :ets.lookup_element(table_ref, key, 2, nil) end)
  end

  # Note: we assume, as GTFS does, that 12:00:00 always occurs exactly once per day regardless of
  # time change rules.
  defp to_unix!({year, month, day}, offset, zone) do
    {:ok, noon} = NaiveDateTime.new(year, month, day, 12, 0, 0)
    (noon |> DateTime.from_naive!(zone) |> DateTime.to_unix()) + offset
  end

  @impl GenStage
  def init(opts) do
    {:consumer, [], opts}
  end

  @impl GenStage
  def handle_events(events, _from, state) do
    new_table = events |> List.flatten() |> Map.new() |> handle_files()

    if not is_nil(new_table) do
      old_table = :persistent_term.get(@table, nil)
      :persistent_term.put(@table, new_table)
      if not is_nil(old_table), do: :ets.delete(old_table)
    end

    state = update_waiters(state, new_table)

    {:noreply, [], state, :hibernate}
  end

  @impl GenStage
  def handle_cast({:waiting_for_data, waiter}, waiters) do
    table_ref = :persistent_term.get(@table, nil)

    state = update_waiters([waiter | waiters], table_ref)
    {:noreply, [], state, :hibernate}
  end

  defp update_waiters(waiters, table_ref) do
    if is_nil(table_ref) do
      waiters
    else
      Logger.info(
        "updating #{length(waiters)} waiters with new table reference #{inspect(table_ref)}"
      )

      for waiter <- waiters do
        send(waiter, {:gtfs_stop_times_ready, table_ref})
      end

      []
    end
  end

  defp handle_files(%{
         "agency.txt" => agencies,
         "routes.txt" => routes,
         "stop_times.txt" => stop_times,
         "trips.txt" => trips
       }) do
    trip_time_zones = trip_time_zones(agencies, routes, trips)
    inserts = stop_times_inserts(stop_times, trip_time_zones)

    table_ref = :ets.new(@table, [:public, :set])
    :ets.insert(table_ref, inserts)

    if inserts != [] do
      Logger.info(fn -> "#{__MODULE__}: updated with #{length(inserts)} records" end)
    end

    table_ref
  end

  defp handle_files(_), do: nil

  # Determine the time zone that each trip's stop times should be interpreted in.
  defp trip_time_zones(agencies, routes, trips) do
    agency_time_zones = csv_into_map(agencies, &{&1["agency_id"], copy(&1["agency_timezone"])})
    route_time_zones = csv_into_map(routes, &{&1["route_id"], agency_time_zones[&1["agency_id"]]})
    csv_into_map(trips, &{&1["trip_id"], route_time_zones[&1["route_id"]]})
  end

  defp csv_into_map(csv, func) do
    csv
    |> Helpers.io_stream()
    |> CSV.decode(headers: true)
    |> Stream.flat_map(fn
      {:ok, row} -> [func.(row)]
      {:error, _} -> []
    end)
    |> Enum.into(%{})
  end

  defp stop_times_inserts(stop_times, trip_time_zones) do
    inserts_by_trip_id_stop_sequence =
      stop_times
      |> Helpers.io_stream()
      |> CSV.decode(headers: true, num_workers: System.schedulers())
      |> Enum.flat_map(fn
        {:ok, %{"trip_id" => trip_id} = row} -> build_inserts(row, trip_time_zones[trip_id])
        {:error, _} -> []
      end)

    inserts_by_trip_id =
      Enum.reduce(inserts_by_trip_id_stop_sequence, %{}, fn {
                                                              {trip_id, stop_sequence},
                                                              {stop_id, arrival, departure,
                                                               time_zone, _pick_up?, _drop_off?}
                                                            },
                                                            acc ->
        Map.update(
          acc,
          trip_id,
          [{stop_sequence, stop_id, arrival, departure, time_zone}],
          fn trip_stop_times ->
            [
              {stop_sequence, stop_id, arrival, departure, time_zone}
              | trip_stop_times
            ]
          end
        )
      end)
      |> Map.to_list()
      |> Enum.map(fn {trip_id, stop_times} ->
        sorted_stop_times =
          Enum.sort_by(stop_times, fn {stop_sequence, _stop_id, _arrival, _departure, _time_zone} ->
            stop_sequence
          end)

        {trip_id, sorted_stop_times}
      end)

    inserts_by_trip_id_stop_sequence ++ inserts_by_trip_id
  end

  defp build_inserts(row, time_zone) when is_binary(time_zone) do
    trip_id = copy(row["trip_id"])
    stop_sequence = String.to_integer(row["stop_sequence"])

    stop_id = copy(row["stop_id"])
    arrival = time_to_offset(row["arrival_time"])
    departure = time_to_offset(row["departure_time"])
    pick_up? = type_to_boolean(row["pickup_type"])
    drop_off? = type_to_boolean(row["drop_off_type"])

    [
      {{trip_id, stop_sequence}, {stop_id, arrival, departure, time_zone, pick_up?, drop_off?}}
    ]
  end

  defp build_inserts(_, _), do: []

  @twelve_hours 12 * 60 * 60

  # Convert a GTFS "time" to an offset in seconds from noon, which as per the spec is what GTFS
  # times actually mean (rather, they are an "offset from 12 hours before noon"; we pre-subtract
  # the 12-hour offset as well).
  defp time_to_offset(
         <<hour::binary-size(2), ":", minute::binary-size(2), ":", second::binary-size(2)>>
       ) do
    String.to_integer(hour) * 60 * 60 +
      String.to_integer(minute) * 60 +
      String.to_integer(second) -
      @twelve_hours
  end

  defp time_to_offset(
         <<_hour::binary-size(1), ":", _min::binary-size(2), ":", _sec::binary-size(2)>> = time
       ) do
    time_to_offset("0" <> time)
  end

  defp type_to_boolean("1"), do: false
  defp type_to_boolean(_), do: true
end

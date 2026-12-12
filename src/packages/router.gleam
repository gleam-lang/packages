import gleam/float
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/time/calendar
import gleam/time/timestamp
import gleam/uri
import packages/storage
import packages/web.{type Context}
import packages/web/page
import wisp.{type Request, type Response}

pub fn handle_request(
  request: Request,
  make_context: fn() -> Context,
) -> Response {
  let context = make_context()
  use request <- middleware(request, context)

  case request.path_segments(request) {
    [] -> search(request, context)
    ["internet-points"] -> internet_points(context)
    ["internet-points", year] -> year_internet_points(year, context)
    ["api"] -> api(request, context)
    ["api", "packages"] -> api_packages(request, context)
    ["api", "packages", name] -> api_package(request, context, name)
    _ -> wisp.redirect(to: "/")
  }
}

pub fn middleware(
  req: Request,
  ctx: Context,
  handle_request: fn(Request) -> Response,
) -> Response {
  let req = wisp.method_override(req)
  use <- wisp.log_request(req)
  use <- wisp.rescue_crashes
  use req <- wisp.handle_head(req)
  use <- wisp.serve_static(req, under: "/static", from: ctx.static_directory)

  handle_request(req)
}

fn api(request: Request, context: Context) -> Response {
  use <- wisp.require_method(request, http.Get)
  let time = fn(timestamp) {
    json.string(timestamp.to_rfc3339(timestamp, calendar.utc_offset))
  }
  let url = "https://github.com/gleam-lang/packages/commit/" <> context.git_sha
  json.object([
    #("version", json.string(context.git_sha)),
    #("code", json.string(url)),
    #("started-at", time(context.start_time)),
    #("built-at", time(context.build_time)),
  ])
  |> json.to_string()
  |> wisp.json_response(200)
}

fn api_packages(request: Request, context: Context) -> Response {
  use <- wisp.require_method(request, http.Get)

  let search_term = get_search_parameter(request)
  let assert Ok(search_outcome) =
    storage.search_packages(context.db, context.search_index, search_term)

  let #(packages, hints) = case search_outcome {
    _ if search_term == "" -> #([], ["query parameter missing: search"])
    storage.DidYouMean(suggestion:) -> #([], ["did you mean: " <> suggestion])
    storage.Packages(packages:) -> #(packages, [])
  }

  json.object([
    #("data", json.array(packages, package_to_json(_, option.None))),
    #("hints", json.array(hints, json.string)),
  ])
  |> json.to_string()
  |> wisp.json_response(200)
}

fn api_package(req: Request, ctx: Context, name: String) -> Response {
  use <- wisp.require_method(req, http.Get)

  let json = {
    use package <- result.try(storage.get_package(ctx.db, name))
    use releases <- result.try(storage.get_releases(ctx.db, name))
    let json = package_to_json(package, option.Some(releases))
    let json = json.object([#("data", json)])
    Ok(json)
  }

  case json {
    Ok(json) -> json |> json.to_string() |> wisp.json_response(200)
    Error(_) -> wisp.not_found()
  }
}

pub fn package_to_json(
  package: storage.Package,
  releases: option.Option(List(storage.Release)),
) -> json.Json {
  let fields = [
    #("name", json.string(package.name)),
    #("description", json.string(package.description)),
    #("latest-version", json.string(package.latest_version)),
    #("repository", json.nullable(package.repository_url, json.string)),
    #("updated-at", json_timestamp(package.updated_in_hex_at)),
    #("owners", json.array(package.owners, json.string)),
    #("total-downloads", json.int(package.downloads_all)),
    #("recent-downloads", json.int(package.downloads_recent)),
  ]

  let fields = case releases {
    option.None -> fields
    option.Some(releases) -> {
      let releases =
        releases
        |> list.sort(fn(a, b) {
          timestamp.compare(b.inserted_in_hex_at, a.inserted_in_hex_at)
        })
        |> json.array(fn(release) {
          json.object([
            #("version", json.string(release.version)),
            #("downloads", json.int(release.downloads)),
            #("updated-at", json_timestamp(release.updated_in_hex_at)),
          ])
        })
      list.append(fields, [#("releases", releases)])
    }
  }

  json.object(fields)
}

fn year_internet_points(year: String, ctx: Context) -> Response {
  case int.parse(year) {
    Ok(year) -> {
      let assert Ok(internet_points) =
        storage.year_internet_points(ctx.db, year)
      page.year_internet_points(year, internet_points)
      |> wisp.html_response(200)
    }
    Error(_) -> wisp.not_found()
  }
}

fn internet_points(ctx: Context) -> Response {
  let assert Ok(internet_points) = storage.internet_points(ctx.db)
  page.internet_points(internet_points)
  |> wisp.html_response(200)
}

fn search(request: Request, context: Context) -> Response {
  let search_term = get_search_parameter(request)
  let assert Ok(search_outcome) = case search_term {
    "" ->
      storage.packages_most_recent_first(context.db)
      |> result.map(storage.Packages)

    _ -> storage.search_packages(context.db, context.search_index, search_term)
  }

  case search_outcome {
    storage.Packages(packages:) ->
      page.packages_list(packages, search_term)
      |> wisp.html_response(200)

    storage.DidYouMean(suggestion:) ->
      page.did_you_mean(suggestion, search_term)
      |> wisp.html_response(200)
  }
}

fn get_search_parameter(request: Request) -> String {
  request.query
  |> option.to_result(Nil)
  |> result.try(uri.parse_query)
  |> result.try(list.key_find(_, "search"))
  |> result.unwrap("")
  |> string.trim
}

fn json_timestamp(timestamp: timestamp.Timestamp) -> json.Json {
  timestamp
  |> timestamp.to_unix_seconds
  |> float.round
  |> json.int
}

###Code von Maximilian Ilzhöfer für DMUN e.V.
###Versenden von Slack-Nachrichten aus einem standartisierten Masterplan

options(shiny.host = "0.0.0.0")
options(shiny.port = 8888)

#Clear all Variables
rm(list = ls(all.names=TRUE))

library(shiny)
library(bslib)
library(shinyjs)
library(stringdist)
#library(tidyverse)
library(purrr)
library(dplyr)
library(stringr)
library(magrittr)
library(data.table)
library(readxl)
library(openxlsx)
library(listviewer)
library(reactR)
library(httr)
library(googlesheets4)
library(jsonlite)


# =========================================================================
# OFFENE VERSION ("Open")
# -------------------------------------------------------------------------
# Kein fest hinterlegtes Slack-Token mehr. Jede Nutzerin / jeder Nutzer gibt
# beim Verbinden ein eigenes Slack-Bot-Token ein. Das Token wird AUSSCHLIESS-
# LICH in der jeweiligen Shiny-Session gehalten (reactiveValues im server,
# siehe unten) und niemals in Sys.setenv, in ~/.slackr oder sonst prozessweit
# geschrieben. Dadurch ist es pro Session gueltig, nicht serverweit, und zwei
# parallele Nutzer:innen koennen sich nicht gegenseitig ueberschreiben.
#
# Hinweis zur Slack-API: Wir rufen die Slack-Web-API direkt per httr auf und
# uebergeben das Token bei jedem Aufruf explizit. Das ersetzt die frueheren
# slackr_setup()/slackr_*()-Aufrufe, die intern prozessweite Umgebungs-
# variablen genutzt haetten (und damit nicht session-sicher gewesen waeren).
# =========================================================================

# kleiner Null-Coalescing-Helfer (vor den Helfern definiert, die ihn nutzen)
`%||%` <- function(a, b) if (is.null(a) || length(a) == 0 || is.na(a[1])) b else a

# ---- Slack-Web-API-Helfer (token wird IMMER explizit uebergeben) --------
slack_api <- function(method, token, body = list()) {
  resp <- httr::POST(
    url    = paste0("https://slack.com/api/", method),
    httr::add_headers(Authorization = paste("Bearer", token)),
    body   = body,
    encode = "form"
  )
  out <- tryCatch(httr::content(resp, as = "parsed", type = "application/json"),
                  error = function(e) list(ok = FALSE, error = "parse_error"))
  if (is.null(out$ok)) out$ok <- FALSE
  out
}

# auth.test -> prueft Token, liefert ok / team / user
slack_auth_test <- function(token) {
  if (is.null(token) || !nzchar(token)) return(list(ok = FALSE))
  slack_api("auth.test", token)
}

# users.list -> alle (nicht geloeschten) User als data.table mit id/real_name
slack_fetch_users <- function(token) {
  empty <- data.table(id = character(), real_name = character(), deleted = logical())
  if (is.null(token) || !nzchar(token)) return(empty)
  members <- list(); cursor <- ""
  repeat {
    body <- list(limit = 200)
    if (nzchar(cursor)) body$cursor <- cursor
    res <- slack_api("users.list", token, body)
    if (!isTRUE(res$ok)) break
    members <- c(members, res$members)
    cursor <- tryCatch(res$response_metadata$next_cursor, error = function(e) "")
    if (is.null(cursor) || !nzchar(cursor)) break
  }
  if (length(members) == 0) return(empty)
  dt <- data.table(
    id        = vapply(members, function(m) m$id %||% NA_character_, character(1)),
    real_name = vapply(members, function(m) (m$real_name %||% m$name) %||% NA_character_, character(1)),
    deleted   = vapply(members, function(m) isTRUE(m$deleted), logical(1))
  )
  dt[deleted == FALSE]
}

# conversations.list -> Channels, in denen der Bot Mitglied ist (dorthin kann
# er zuverlaessig posten). Liefert data.table mit id/name, nach Name sortiert.
slack_fetch_channels <- function(token) {
  empty <- data.table(id = character(), name = character())
  if (is.null(token) || !nzchar(token)) return(empty)
  chans <- list(); cursor <- ""
  repeat {
    body <- list(limit = 200,
                 types = "public_channel,private_channel",
                 exclude_archived = "true")
    if (nzchar(cursor)) body$cursor <- cursor
    res <- slack_api("conversations.list", token, body)
    if (!isTRUE(res$ok)) break
    chans <- c(chans, res$channels)
    cursor <- tryCatch(res$response_metadata$next_cursor, error = function(e) "")
    if (is.null(cursor) || !nzchar(cursor)) break
  }
  if (length(chans) == 0) return(empty)
  dt <- data.table(
    id        = vapply(chans, function(c) c$id %||% NA_character_, character(1)),
    name      = vapply(chans, function(c) c$name %||% NA_character_, character(1)),
    is_member = vapply(chans, function(c) isTRUE(c$is_member), logical(1))
  )
  dt <- dt[is_member == TRUE]
  dt[order(name), .(id, name)]
}

# chat.postMessage -> DM/Channel-Nachricht, gibt Slack-Antwort zurueck
slack_post_message <- function(token, channel, text) {
  slack_api("chat.postMessage", token,
            list(channel = channel, text = text, as_user = "true"))
}

# ---- Google-Auth (optional) ---------------------------------------------
# In der offenen Version optional: ist kein Service-Account hinterlegt, startet
# die App trotzdem; "Google-Tools" funktioniert dann nicht, der Excel-Upload
# aber sehr wohl. Sind beide Variablen gesetzt, wird wie bisher angemeldet.
googleauth.email  <- Sys.getenv("GOOGLEAUTH_EMAIL")
googleauth.secret <- Sys.getenv("GOOGLEAUTH_SECRET")
if (nzchar(googleauth.email) && nzchar(googleauth.secret)) {
  google_auth_json <- toJSON(list(type = "service_account",
                                  private_key  = googleauth.secret,
                                  client_email = googleauth.email,
                                  token_uri    = "https://oauth2.googleapis.com/token"),
                             auto_unbox = TRUE)
  try(gs4_auth(path = google_auth_json), silent = TRUE)
}

# Hilfsfunktionen ------------------------------------------------------------
# Namens-Matching: normalisiert (Kleinschreibung, Umlaute, Diakritika, Satzzeichen),
# vergleicht token-sortiert per Jaro-Winkler und beruecksichtigt Teilmengen
# (z. B. fehlende Mittelnamen / Initialen). Robuster als reines adist().
normalize_name <- function(x) {
  x <- as.character(x); x[is.na(x)] <- ""
  # Code-Point-basiert -> komplett locale-unabhaengig (wichtig fuer Alpine/C-Locale).
  # Faltet Gross->Klein, Umlaute/ss, gaengige Diakritika; alles andere -> Leerzeichen.
  fold_one <- function(s) {
    cps <- utf8ToInt(enc2utf8(s))
    if (length(cps) == 0) return("")
    pieces <- vapply(cps, function(cp) {
      if (cp >= 65 && cp <= 90)  return(intToUtf8(cp + 32))
      if (cp >= 97 && cp <= 122) return(intToUtf8(cp))
      if (cp >= 48 && cp <= 57)  return(intToUtf8(cp))
      switch(as.character(cp),
             "228"="ae","246"="oe","252"="ue","223"="ss",
             "196"="ae","214"="oe","220"="ue",
             "233"="e","232"="e","234"="e","235"="e",
             "225"="a","224"="a","226"="a","227"="a","229"="a",
             "237"="i","236"="i","238"="i","239"="i","305"="i",
             "243"="o","242"="o","244"="o","245"="o","248"="o",
             "250"="u","249"="u","251"="u",
             "241"="n","231"="c","253"="y","255"="y",
             " ")
    }, character(1))
    paste(pieces, collapse = "")
  }
  out <- vapply(x, fold_one, character(1), USE.NAMES = FALSE)
  out <- gsub("\\s+", " ", out)
  trimws(out)
}
token_sort <- function(x) {
  toks <- strsplit(x, " ", fixed = TRUE)[[1]]
  toks <- toks[toks != ""]
  paste(sort(toks), collapse = " ")
}
name_similarity <- function(a, b) {
  na <- normalize_name(a); nb <- normalize_name(b)
  if (na == "" || nb == "") return(0)
  ta <- strsplit(na, " ", fixed = TRUE)[[1]]; ta <- ta[ta != ""]
  tb <- strsplit(nb, " ", fixed = TRUE)[[1]]; tb <- tb[tb != ""]
  jw <- stringdist::stringsim(token_sort(na), token_sort(nb), method = "jw", p = 0.1)
  inter <- length(intersect(ta, tb))
  setsim <- if (length(ta) && length(tb)) inter / max(length(ta), length(tb)) else 0
  max(jw, setsim)
}
best_match <- function(name, candidates) {
  candidates <- as.character(candidates)
  if (length(candidates) == 0) return(list(name = NA_character_, score = 0))
  qn <- normalize_name(name); qs <- token_sort(qn)
  qt <- strsplit(qn, " ", fixed = TRUE)[[1]]; qt <- qt[qt != ""]
  cn <- normalize_name(candidates)               # Kandidaten nur einmal normalisieren
  sc <- vapply(seq_along(candidates), function(k) {
    nb <- cn[k]
    if (qn == "" || nb == "") return(0)
    tb <- strsplit(nb, " ", fixed = TRUE)[[1]]; tb <- tb[tb != ""]
    jw <- stringdist::stringsim(qs, token_sort(nb), method = "jw", p = 0.1)
    inter <- length(intersect(qt, tb))
    setsim <- if (length(qt) && length(tb)) inter / max(length(qt), length(tb)) else 0
    max(jw, setsim)
  }, numeric(1))
  j <- which.max(sc)
  list(name = candidates[j], score = unname(sc[j]))
}
match_quality <- function(score) {
  if (is.na(score)) return("poor")
  if (score >= 0.90) "good" else if (score >= 0.75) "weak" else "poor"
}
# Null/Leer-Default
or_default <- function(a, b) {
  if (is.null(a) || length(a) == 0) return(b)
  if (length(a) == 1 && (is.na(a) || a == "")) return(b)
  a
}

# Define UI -------------------------------------------------------------------
# bslib re-skin. ALL input/output IDs are preserved exactly so the server below
# is untouched. Server-side modalDialogs inherit this theme automatically.

dmun_theme <- bs_theme(
  version = 5,
  primary   = "#2563A8",   # DMUN blue (from logo swoosh)
  secondary = "#5B9BD5",
  success   = "#2E8B57",
  base_font = font_collection("Segoe UI", "system-ui", "-apple-system",
                              "Helvetica Neue", "Arial", "sans-serif"),
  "border-radius"      = "0.65rem",
  "card-border-color"  = "rgba(0,0,0,.06)",
  "card-cap-bg"        = "rgba(37,110,168,.06)"
)

# small helper for the numbered step badges in card headers
step_header <- function(n, title, subtitle = NULL) {
  div(
    class = "d-flex align-items-center gap-2",
    span(
      class = "d-inline-flex justify-content-center align-items-center fw-bold",
      style = paste0(
        "width:26px;height:26px;border-radius:50%;",
        "background:#2563A8;color:#fff;font-size:.85rem;flex:0 0 auto;"),
      n
    ),
    div(
      span(class = "fw-semibold", title),
      if (!is.null(subtitle)) div(class = "text-muted small", subtitle)
    )
  )
}

ui <- page_sidebar(
  theme  = dmun_theme,
  window_title = "DMUN TMK-Bot",
  fillable = FALSE,

  useShinyjs(),

  tags$head(
    tags$link(rel = "shortcut icon", href = "favicon.ico"),
    tags$style(HTML("
      .tmk-status { white-space:pre-line; line-height:1.4; }
      .card-header { font-weight:600; }
      .tmk-result:empty { display:none; }
      /* selectize dropdowns are re-parented to <body>; keep them above cards */
      .selectize-dropdown { z-index: 3000 !important; }
      .tmk-msg { white-space: pre-wrap; font-family: SFMono-Regular,Consolas,Menlo,monospace; font-size:.8rem; background:#fbfcfe; border:1px solid rgba(0,0,0,.08); border-radius:.45rem; padding:10px 12px; margin:.6rem 0 0; max-height:340px; overflow:auto; }
      .tmk-badges .badge { font-weight:600; }
      .tmk-dot { display:inline-block; width:.6rem; height:.6rem; border-radius:50%; background:#9aa4b2; flex:0 0 auto; }
      .tmk-dot.on { background:#2e9e5b; box-shadow:0 0 0 .18rem rgba(46,158,91,.18); }
      .tmk-conn { line-height:1.4; }
    ")),
    tags$script(HTML("
      // Race-Fix: Beim Wechsel des Blattes blockt R waehrend des Einlesens.
      // Der Client zeigt solange die ALTEN Spalten. Deshalb sperren wir den
      // Namens-Dropdown sofort clientseitig (vor dem Server-Roundtrip) und
      // geben ihn erst frei, wenn der Server die neuen Spalten gemeldet hat.
      $(document).on('shiny:inputchanged', function(e){
        if (e.name === 'excel.sheet') {
          var el = document.getElementById('first.name');
          if (el && el.selectize) { el.selectize.disable(); }
        }
      });
      Shiny.addCustomMessageHandler('tmk_firstname_ready', function(x){
        var el = document.getElementById('first.name');
        if (el && el.selectize) { el.selectize.enable(); }
      });
    "))
  ),

  # ---- Title bar -----------------------------------------------------------
  title = div(
    class = "d-flex align-items-center justify-content-between w-100",
    div(
      class = "d-flex align-items-center gap-3",
      img(src = "dmunlogo.png", height = "34px"),
      img(src = "mascot/agenda-avatar.webp", height = "40px",
          alt = "Agenda", title = "Agenda plant, Ping stellt zu"),
      div(
        div(class = "fw-bold", style = "font-size:1.15rem;line-height:1.1;",
            "TMK-Bot"),
        div(class = "text-muted small",
            "Personalisierte Zeitpl\u00e4ne \u00fcber Slack versenden")
      )
    ),
    input_dark_mode(id = "dark_mode", mode = "light")
  ),

  # ---- Sidebar: setup ------------------------------------------------------
  sidebar = sidebar(
    width = 360,
    title = "Konfiguration",
    padding = c(12, 14),

    # Step 1 - connection
    card(
      card_header(step_header("1", "Verbindung")),
      card_body(
        uiOutput("slack.status"),
        div(
          class = "d-grid gap-2",
          actionButton("change_ws", "Workspace wechseln",
                       icon = icon("right-left"),
                       class = "btn-outline-primary btn-sm"),
          actionButton("google_ws", "Google-Tools",
                       icon = icon("table"),
                       class = "btn-outline-secondary btn-sm"),
          actionButton("refresh_slack", "Slack-Daten aktualisieren",
                       icon = icon("rotate"),
                       class = "btn-outline-secondary btn-sm")
        )
      )
    ),

    # Step 2 - data source
    card(
      card_header(step_header("2", "Datenquelle")),
      card_body(
        fileInput("orig.file", label = "Masterplan (.xlsx)",
                  multiple = FALSE, accept = ".xlsx",
                  buttonLabel = "Durchsuchen",
                  placeholder = "Masterplan hochladen"),
        helpText("Alternativ \u00fcber \"Google-Tools\" ein Sheet anbinden."),
        # selectizeInput (not selectInput) so we can pass dropdownParent = "body".
        # updateSelectInput() in the server still targets these correctly.
        selectizeInput("excel.sheet", label = "Blatt w\u00e4hlen",
                       choices = "Bitte zuerst Excel hochladen",
                       options = list(dropdownParent = "body")),
        selectizeInput("first.name", label = "Erste Personen-Spalte",
                       choices = "Bitte zuerst Excel hochladen",
                       options = list(dropdownParent = "body"))
      )
    )
  ),

  # ---- Main: build, review, send ------------------------------------------
  layout_columns(
    col_widths = 12,
    gap = "1rem",

    # Step 3 - build + preview
    card(
      card_header(
        step_header("3", "Nachrichten erstellen & pr\u00fcfen",
                    "Treffer pr\u00fcfen, Empf\u00e4nger ggf. korrigieren, dann versenden.")
      ),
      card_body(
        min_height = "540px",
        div(
          class = "d-flex justify-content-between align-items-center mb-3 flex-wrap gap-2",
          div(
            class = "d-flex align-items-center gap-3 flex-wrap",
            shinyjs::disabled(
              actionButton("exclude_empty", "Leere Zeitpl\u00e4ne ausschlie\u00dfen",
                           icon = icon("eraser"),
                           class = "btn-outline-secondary btn-sm")
            )
          ),
          shinyjs::disabled(
            actionButton("build.messages", "Nachrichten erstellen",
                         icon = icon("wand-magic-sparkles"),
                         class = "btn-primary")
          )
        ),
        uiOutput("messages_ui")
      )
    ),

    # Step 4 - send
    card(
      card_header(step_header("4", "Versenden")),
      card_body(
        layout_columns(
          col_widths = c(7, 5),
          class = "align-items-center",
          div(
            checkboxInput("test", "An Test-Channel senden (kein Versand an echte User)",
                          value = TRUE),
            selectizeInput("test_channel_select", label = "Test-Channel",
                           choices = c("Erst Workspace verbinden" = ""),
                           options = list(dropdownParent = "body")),
            div(class = "text-muted small",
                "Es erscheinen nur Channels, in denen der Bot Mitglied ist. ",
                "Bot per ", code("/invite @AppName"),
                " in den Channel einladen, damit er hier ausw\u00e4hlbar wird."),
            div(class = "text-muted small mt-1",
                "Test-Schalter zuerst ausschalten, um wirklich zu versenden.")
          ),
          div(
            # Wrapper traegt den Hover-Text, da deaktivierte Buttons selbst
            # keine Maus-Events ausloesen. Der Text wird dynamisch gesetzt.
            span(
              id = "send_wrap", class = "d-grid", style = "width:100%;",
              title = "Erst Workspace verbinden, Nachrichten erstellen und \u2013 im Testmodus \u2013 einen Test-Channel w\u00e4hlen.",
              shinyjs::disabled(
                actionButton("slack.send", "Nachrichten versenden",
                             icon = icon("paper-plane"),
                             class = "btn-success btn-lg")
              )
            )
          )
        ),
        div(class = "tmk-result alert alert-info mt-3 mb-0",
            role = "status",
            textOutput("slack.output"))
      )
    )
  )
)

server <- function(input, output, session) {
  ##Hier werden 2 Variablen definiert, welche global geändert werden können
  #Die für den Text
  variables<-reactiveValues()
  #Der für die Output-Message
  slack.output.message<-reactiveValues(msg=NULL)
  #Und für den Status-Text
  slack.status.message<-reactiveValues(msg=NULL)
  #Und für den Status-Text
  google.status.message<-reactiveValues(msg=NULL)
  #Und für den Status-Text
  mapping.status.message<-reactiveValues(msg=NULL)
  #init
  input.google<-reactiveValues(sheet=NULL)

  # ---- Session-scoped Slack-Status ---------------------------------------
  # Alle Slack-relevanten Daten leben NUR in dieser Session. Nichts davon wird
  # prozessweit (Sys.setenv / ~/.slackr) gespeichert -> Token gilt pro Session,
  # nicht serverweit, und parallele Nutzer:innen stoeren sich nicht.
  ws <- reactiveValues(
    token        = NULL,        # Slack-Bot-Token der aktuellen Session
    connected    = FALSE,
    team         = NA_character_,
    user_name    = NA_character_,
    test.channel = "",          # ID des gewaehlten Test-Channels
    user         = data.table(id = character(), real_name = character()),
    channels     = data.table(id = character(), name = character()),
    age          = NA_character_
  )

  # --- UI-Gating: Buttons erst freischalten, wenn der vorherige Schritt erledigt ist
  # "Nachrichten erstellen": erst aktiv, wenn eine Datenquelle geladen und die
  # erste Personen-Spalte gewaehlt wurde (first.name ist dann keine Platzhalter-Zeile).
  observe({
    shinyjs::toggleState(
      "build.messages",
      condition = isTruthy(input$first.name) &&
        input$first.name != "Bitte zuerst Excel hochladen"
    )
  })
  # "Nachrichten versenden": aktiv, wenn Nachrichten erzeugt wurden, ein
  # Workspace verbunden ist und – im Testmodus – ein Test-Channel gewaehlt ist.
  observe({
    has.msgs   <- !is_empty(variables$final.list)
    connected  <- isTRUE(ws$connected)
    test.ready <- !isTRUE(input$test) || nzchar(ws$test.channel %||% "")
    enabled    <- has.msgs && connected && test.ready
    shinyjs::toggleState("slack.send", condition = enabled)

    # Hover-Text auf dem Wrapper setzen: bei aktivem Button leer, sonst der Grund.
    reason <- if (enabled) {
      ""
    } else if (!connected) {
      "Zuerst \u00fcber \u201eWorkspace wechseln\u201c einen Slack-Workspace verbinden."
    } else if (!has.msgs) {
      "Zuerst eine Datenquelle laden und \u201eNachrichten erstellen\u201c klicken."
    } else {
      "Im Testmodus zuerst einen Test-Channel w\u00e4hlen (Bot muss Mitglied des Channels sein)."
    }
    shinyjs::runjs(sprintf(
      "var el=document.getElementById('send_wrap'); if(el){el.title=%s;}",
      jsonlite::toJSON(reason, auto_unbox = TRUE)
    ))
  })
  
  #Hier wird die Slack-Status-Nachricht erstellt (liest aus der Session).
  #Darf nur aus reaktiven Kontexten (observe/observeEvent/render) gerufen werden.
  slack.status<-function(){
    list(
      connected = isTRUE(ws$connected),
      team      = ws$team,
      user      = ws$user_name,
      age       = ws$age
    )
  }
  # Initialer (statischer) Status – kein Lesen von reactiveValues beim Server-Start
  slack.status.message$msg<-list(connected = FALSE, team = NA_character_,
                                 user = NA_character_, age = NA_character_)
  #Und hier gerendert
  output$slack.status<-renderUI({
    info <- slack.status.message$msg
    if (is.null(info)) return(NULL)
    if (isTRUE(info$connected)) {
      div(
        class = "tmk-conn",
        div(class = "d-flex align-items-center gap-2 mb-1",
            span(class = "tmk-dot on"),
            span(class = "fw-semibold", "Verbunden")),
        div(class = "small",
            "Workspace ", strong(info$team), " · User ", strong(info$user)),
        div(class = "small text-muted",
            paste0("Daten aktualisiert: ", info$age))
      )
    } else {
      div(
        class = "tmk-conn",
        div(class = "d-flex align-items-center gap-2",
            span(class = "tmk-dot off"),
            span(class = "fw-semibold", "Nicht verbunden"))
      )
    }
  })
  
  #Hier ist die Logik zum Verbinden eines Workspaces (offene Version)
  #Das Pop-Up fragt nur das Slack-Token ab. Den Test-Channel waehlt man danach
  #ueber das Dropdown im Schritt "Versenden" (es wird aus Slack befuellt).
  WS_Popup <- function() {
    modalDialog(
      title = "Slack-Workspace verbinden",
      p(class = "text-muted small",
        "Gib ein Slack-Bot-Token (beginnt mit ", code("xoxb-"),
        ") ein. Das Token wird nur f\u00fcr diese Session verwendet und ",
        strong("nicht"), " auf dem Server gespeichert."),
      passwordInput("slack_token_input", "Slack-Bot-Token", value = "",
                    placeholder = "xoxb-..."),
      uiOutput("connect_status"),
      footer = tagList(
        modalButton("Abbrechen"),
        actionButton("connect_ws", "Verbinden",
                     icon = icon("plug"), class = "btn-primary")
      ),
      easyClose = TRUE
    )
  }
  # Status-/Fehlermeldung innerhalb des Verbinden-Dialogs
  connect.message <- reactiveValues(msg = NULL)
  # Zeige das Pop-Up wenn der Button genutzt wird
  observeEvent(input$change_ws, {
    connect.message$msg <- NULL
    showModal(WS_Popup())
  })
  output$connect_status <- renderUI({
    if (is.null(connect.message$msg)) return(NULL)
    div(class = "small text-danger mt-2", connect.message$msg)
  })

  ##Verbindungs-Logik: prueft Token live und laedt User – alles session-scoped
  observeEvent(input$connect_ws, {
    token <- trimws(input$slack_token_input %||% "")
    if (!nzchar(token)) {
      connect.message$msg <- "Bitte ein Token eingeben."
      return(invisible(NULL))
    }
    progress <- shiny::Progress$new()
    progress$set(message = "Verbinde mit Slack", value = 0.3)
    on.exit(progress$close())

    cur.status <- slack_auth_test(token)
    if (!isTRUE(cur.status$ok)) {
      ws$connected <- FALSE
      connect.message$msg <- paste0(
        "Verbindung fehlgeschlagen",
        if (!is.null(cur.status$error)) paste0(" (", cur.status$error, ")") else "",
        ". Token pr\u00fcfen.")
      slack.status.message$msg <- slack.status()
      return(invisible(NULL))
    }

    progress$set(message = "Lade Slack-User und Channels", value = 0.7)
    # Token + Daten ausschliesslich in der Session ablegen
    ws$token        <- token
    ws$connected    <- TRUE
    ws$team         <- cur.status$team %||% NA_character_
    ws$user_name    <- cur.status$user %||% NA_character_
    ws$user         <- slack_fetch_users(token)
    ws$channels     <- slack_fetch_channels(token)
    ws$age          <- format(Sys.time(), format = "%A, %d. %B %Y %H:%M:%S")

    # Test-Channel-Dropdown befuellen (Channels, in denen der Bot Mitglied ist)
    ch <- ws$channels
    if (nrow(ch) > 0) {
      choices <- stats::setNames(ch$id, paste0("#", ch$name))
      choices <- c(c("Bitte Test-Channel w\u00e4hlen" = ""), choices)
    } else {
      choices <- c("Keine Channels gefunden (Bot einladen)" = "")
    }
    updateSelectizeInput(session, "test_channel_select",
                         choices = choices, selected = "")
    ws$test.channel <- ""

    connect.message$msg <- NULL
    removeModal()
    slack.status.message$msg <- slack.status()
  })

  # Auswahl im Dropdown -> Session-Test-Channel (nur in dieser Session)
  observeEvent(input$test_channel_select, {
    ws$test.channel <- input$test_channel_select %||% ""
  }, ignoreInit = TRUE)
  
  #Hier ist die Logik für das Google-Zeugs
  Google_Popup <- function(default.sheet="") {
    modalDialog(
      title = "Google-Actions",
      textInput("google.sheet.id","Link zum Sheet",value = default.sheet),
      textOutput("google"),
      div(actionButton("use_google_sheet","Als input nutzen"),actionButton("google_sheet_mapping","Sheet Mapping")),
      
      footer = tagList(
        modalButton("Abbrechen")
      ),
      easyClose = FALSE,
      size="l"
    )
  }
  
  # Zeige das Pop-Up wenn der Button genutzt wird
  observeEvent(input$google_ws, {
    showModal(Google_Popup(default.sheet=""))
  })
  #Hier wird das Google-Sheet heruntergeladen in einem try aufgrund möglicher Fehler
  google.sheet<-reactive({
    
    if(nchar(input$google.sheet.id)>5){
      tryCatch( { result <- gs4_get(input$google.sheet.id); print(result) }
                , error = function(e) {result <<- NULL})
      return(result)
    }
  })
  ##Hier wird die Nachricht im Pop-Up generiert. Sagt eigentlich nur, ob verbindung da ist oder nicht
  output$google<-renderText({
    google.status.message
    sheet<-google.sheet()
    if(is.null(sheet$name)==FALSE){
      paste0("Das eingelesene Sheet heißt ",sheet$name)
    }else{
      paste("Kein Google-Sheet gefunden. Stelle sicher, dass es auch ein Sheet und keine .xlsx ist und dass dmun-slack-bot@dmun-auth.iam.gserviceaccount.com Berechtigungen auf das sheet hat")
    }
  })
  
  #Hier wird das Sheet als input genutzt (wenn der Button genutzt wird)
  observeEvent(input$use_google_sheet,{
    input.google$sheet<<-google.sheet()
    removeModal()
  })
  
  #Hier wird das Sheet für das Mapping (wenn der Button genutzt wird)
  observeEvent(input$google_sheet_mapping,{
    input.google$sheet<<-google.sheet()
    #Gehe direkt ins nächste Pop-Up
    showModal(Google_map_Popup())
  })
  
  
  #Hier ist die Logik für das Google-Mapping-Zeugs
  Google_map_Popup <- function() {
    modalDialog(
      title = "Google-Mapping",
      flowLayout(
        selectInput("map.sheet.sheet",label = "Wähle das Blatt",choices = "Bitte zuerst Excel hochladen" ),
        selectInput("map.map.sheet",label = "Wähle das Mapping-Blatt",choices = "Bitte zuerst Excel hochladen" ),
        selectInput("map.first.name",label = "Was ist der erste Name?",choices = "Bitte zuerst Excel hochladen" ),
        selectInput("map.map.name",label = "Was ist die Mapping-Spalte?",choices = "Bitte zuerst Excel hochladen" )
      ),
      div(actionButton("do_google_sheet_mapping","Mapping durchführen")),
      textOutput("mapping.status"),
      footer = tagList(
        modalButton("Schließen")
      ),
      easyClose = FALSE,
      size="l"
    )
  }
  
  #Hier wird das Mapping im Sheet gemacht
  observeEvent(input$do_google_sheet_mapping,{
    message<-as.character()
    #Hole die Infos aus anderen Funktionen
    main.sheet<-read.sheet.map.all()
    mapping.sheet<-read_sheet(input.google$sheet$spreadsheet_id,sheet = input$map.map.sheet)
    mapping.row.name<-input$map.map.name
    
    #Die Tabelle etwas umstellen und selektieren
    mapping.rows<-main.sheet%>%mutate(rowno=1:nrow(.))%>%relocate(rowno)%>%filter(!!as.symbol(mapping.row.name)!=0)%>%select(-(starts_with("sum")))
    
    #Finde heraus, wo die Namen anfangen
    col.names<-colnames(mapping.rows)
    first.name.col<-match(input$map.first.name,col.names)
    mapping.col<-match(mapping.row.name,col.names)
    col.names<-colnames(main.sheet)
    first.name.sheet.col<-match(input$map.first.name,col.names)
    
    #Init Progress-Bar
    progress <- shiny::Progress$new()
    progress$set(message = "Mapping", value = 0)
    #Gehe jede Reihe durch
    for (i in 1:nrow(mapping.rows)) {
      
      #Da es sein kann, dass mehrere Gruppen gemappt werden sollten wird das hier abgefangen
      cur.mapping.row<-mapping.rows[i,]
      mapping.group<-cur.mapping.row[[mapping.col]]%>%str_split(.,";",n=Inf)%>%unlist()
      #Jetzt für jede Gruppe
      for (j in 1:length(mapping.group)) {
        cur.mapping.group<-mapping.group[j]
        #Wenn Mapping Alle dann einfach bei allen eine 1 setzten
        if (tolower(cur.mapping.group)=="alle"){
          cur.mapping.row[first.name.col:ncol(cur.mapping.row)]<-1
        } else{
          #Welche Personen alle in der Mapping-Gruppe sind
          cur.mapping.people<-mapping.sheet%>%filter_at(1,all_vars(. == cur.mapping.group))%>%select(2)%>%as.character()%>%str_split(.,";",n=Inf)
          #auf 1 Setzten wenn vorhanden
          cur.mapping.row[colnames(cur.mapping.row)%in%cur.mapping.people[[1]]]<-1
        }
        
      }
      
      
      
      #und gleich nach google schreiben
      cur.mapping.write<-cur.mapping.row[first.name.col:ncol(cur.mapping.row)]
      
      progress$inc(1/nrow(mapping.rows), detail = paste0("Mappe nun Reihe ",cur.mapping.row$rowno+1," für Gruppe ",cur.mapping.row[[mapping.col]]))
      range_write(ss=input.google$sheet$spreadsheet_id,data=cur.mapping.write,sheet = input$map.sheet.sheet,range=(cell_limits(c(cur.mapping.row$rowno+1, first.name.sheet.col), c(cur.mapping.row$rowno+1, first.name.sheet.col+ncol(cur.mapping.write)))),col_names = FALSE,reformat = FALSE)
      #Return-Nachricht schreiben
      message<-paste0(message,"Reihe ",cur.mapping.row$rowno+1," für Gruppe ",cur.mapping.row[[mapping.col]]," gemappt ")
      
    }
    #In Variable
    mapping.status.message$msg<<-message
    
    
  })
  
  #Hier wird die Return-Nachricht gerendert
  output$mapping.status<-renderText({
    mapping.status.message$msg
  })
  
  #Hier werden die Sheets ausgelesen, wenn Sie hochgeladen wurden
  observe({
    if(is.null(input.google$sheet)==FALSE){
      list.sheets<-sheet.sheets()
      excel<-read.sheet.all()
      excel<-read.sheet.map.all()
    }
  })
  
  #Hier wird das Google Sheet eingelesen und die Cols werden eingelesen und entsprechend angezeigt
  read.sheet.all<-reactive({
    if(is.null(input$orig.file)==TRUE&&input$excel.sheet!="Bitte zuerst Excel hochladen"){
      read.sheet.all<-range_read(input.google$sheet$spreadsheet_id,sheet = input$excel.sheet,col_types = "c")
      col.names<-colnames(read.sheet.all)
      
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "first.name",
        label = "Wähle den ersten Namen",
        choices = col.names,
        selected = NULL
      )
      # Spalten stehen -> Namens-Dropdown wieder freigeben (siehe JS im head)
      session$sendCustomMessage("tmk_firstname_ready", TRUE)
      return(read.sheet.all)
    }
    
  })
  
  #Hier wird das Google Sheet eingelesen und die Cols werden eingelesen und entsprechend angezeigt
  read.sheet.map.all<-reactive({
    if(is.null(input$map.sheet.sheet)==FALSE&&input$map.sheet.sheet!="Bitte zuerst Excel hochladen"){
      read.sheet.map.all<-range_read(input.google$sheet$spreadsheet_id,sheet = input$map.sheet.sheet)
      col.map.names<-colnames(read.sheet.map.all)
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "map.first.name",
        label = "Wähle den ersten Namen",
        choices = col.map.names,
        selected = NULL
      )
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "map.map.name",
        #label = "Wähle den ersten Namen",
        choices = col.map.names,
        selected = NULL
      )
      return(read.sheet.map.all)
    }
    
  })
  
  
  #Hier werden die Sheets auch in die Auswahl übernommen
  sheet.sheets<-reactive({
    if(is.null(input$orig.file)==TRUE){
      list.sheets<-input.google$sheet$sheets$name
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "excel.sheet",
        label = "Wähle das Blatt",
        choices = list.sheets,
        selected = NULL
      )
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "map.sheet.sheet",
        label = "Wähle das Blatt",
        choices = list.sheets,
        selected = NULL
      )
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "map.map.sheet",
        #label = "Wähle das Blatt",
        choices = list.sheets,
        selected = NULL
      )
      
    }
  })
  
  #Hier wird geschaut, ob ein Excel hochgeladen wurde und die Sheets werden ausgeladen
  observe({
    if(is.null(input$orig.file)==FALSE){
      list.sheets<-excel.sheets()
      excel<-read.excel.all()
    }
  })
  #Hier wird das Sheet eingelesen und die Cols werden eingelesen und entsprechend angezeigt
  read.excel.all<-reactive({
    if(is.null(input$orig.file)==FALSE&&input$excel.sheet!="Bitte zuerst Excel hochladen"){
      read.excel.all<-read.xlsx(input$orig.file$datapath,sheet = input$excel.sheet)
      col.names<-colnames(read.excel.all)
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "first.name",
        label = "Wähle den ersten Namen",
        choices = col.names,
        selected = NULL
      )
      # Spalten stehen -> Namens-Dropdown wieder freigeben (siehe JS im head)
      session$sendCustomMessage("tmk_firstname_ready", TRUE)
      return(read.excel.all)
    }
    
  })
  #Hier werden die Sheets auch in die Auswahl übernommen
  excel.sheets<-reactive({
    if(is.null(input$orig.file)==FALSE){
      list.sheets<-excel_sheets(input$orig.file$datapath)
      updateSelectInput(
        session = getDefaultReactiveDomain(),
        "excel.sheet",
        label = "Wähle das Blatt",
        choices = list.sheets,
        selected = NULL
      )
      
    }
  })
  #Hier wird ausgegeben, welches die letzte Kopfzeile ist
  last.head.col<-reactive({
    excel<-read.excel.all()
    #Hier wird für die Google-Sheets noch Reihen ausgeschlossen, welche mit den folgenden Keywörtern anfangen. 
    sheet<-read.sheet.all()%>%select(-(starts_with(c("mapp","group","gruppe","sum"))))
    if(is.null(excel)==FALSE){
      col.names<-colnames(excel)
      last.head.col<-match(input$first.name,col.names)-1
      return(last.head.col)
    }
    if(is.null(sheet)==FALSE){
      col.names<-colnames(sheet)
      last.head.col<-match(input$first.name,col.names)-1
      return(last.head.col)
    }
  })
  
  #Hier werden nach dem Button die Nachrichten erzeugt
  build.slack.messages<-observeEvent(input$build.messages,{
    #Init von Variablen
    output.list <- list()
    slack.output.message$msg<-NULL
    #Infos von vorherigen Funktionen holen
    if(is.null(input$orig.file)==FALSE){
      input.masterplan<-read.excel.all()
    } else {
      #Hier wird für die Google-Sheets noch Reihen ausgeschlossen, welche mit den folgenden Keywörtern anfangen.
      input.masterplan<-read.sheet.all()%>%select(-(starts_with(c("mapp","group","gruppe","sum"))))
    }
    
    last.head.col.num<-last.head.col()
    #Kopfzeile generieren
    input.masterplan<-cbind(input.masterplan[1:last.head.col.num],input.masterplan[(last.head.col.num+1):(ncol(input.masterplan))]%>%mutate_all(~replace(., is.na(.), 0)))
    
    
    #Funktion, damit, wenn die Spalte Teaminfo existiert Personen wissen sollen, wer sonst noch die Aufgabe macht)
    if("Team Info"%in%colnames(input.masterplan)){
      team.info<-input.masterplan[,'Team Info']%>%unlist()%>%as.numeric()
      input.masterplan%<>%rename("(Teammitglieder)"="Team Info")
      input.masterplan[,"(Teammitglieder)"]%<>%replace(., is.na(.), 0)
      for (i in 1:nrow(input.masterplan)) {
        cur.row.masterplan<-input.masterplan[i,]
        if(cur.row.masterplan$`(Teammitglieder)`==1){
          cur.team<-cur.row.masterplan %>% select(where(~ isTRUE(.x == 1))) %>% names()
          cur.team<-cur.team[!(cur.team%in%"(Teammitglieder)")]
          input.masterplan[i,"(Teammitglieder)"]<-paste0("(",paste(cur.team,sep = "", collapse = ","),")")
        }
        
      }
      
      input.masterplan[,"(Teammitglieder)"]%<>%replace(., .==0, "")
      
    }
    
    #Jetzt für alle individuell die Liste aufbauen
    for (i in 1:(ncol(input.masterplan)-last.head.col.num)) {
      
      cur.col.id<-i+last.head.col.num
      cur.col<-input.masterplan[c(1:(last.head.col.num),cur.col.id)]
      cur.recipient<-colnames(cur.col)[last.head.col.num+1]
      cur.col.relevant<-cur.col[cur.col[last.head.col.num+1]==1,]
      setDT(cur.col.relevant)
      cur.message<-rbind(as.list(names(cur.col.relevant)),cur.col.relevant)
      #Bestes Slack-Match per normalisiertem Namensvergleich (best_match oben)
      bm<-best_match(cur.recipient, ws$user[,real_name])
      cur.message<-cur.message[,1:last.head.col.num]
      #Kopfzeile nutzt den Namen aus dem Masterplan (unabhaengig vom Slack-Treffer)
      slack.message_head<-capture.output(write.table(c(paste0("Zeitplan für ", cur.recipient),paste0( "Tag: ",input$excel.sheet)),"",quote = FALSE, row.names = FALSE, na="-", sep="\t",append = TRUE, col.names = FALSE))
      slack.message_head<-paste0(slack.message_head,collapse = "\n")
      slack.message_head<-paste0("\U0001F54A\uFE0F ", slack.message_head)
      if (nrow(cur.col.relevant) == 0) {
        slack.message_head<-paste0(slack.message_head,
          "\nAgenda hat f\u00fcr dich heute nichts eingeplant. Genie\u00df die Pause!")
      }
      slack.message_body<-capture.output(write.table(cur.message[,1:last.head.col.num],"",quote = FALSE, row.names = FALSE, na="-", sep="\t",append = TRUE, col.names = FALSE))
      slack.message_body<-paste0(slack.message_body,collapse = "\n")
      output.list[[cur.recipient]]<-list(
        name.excel    = as.character(cur.recipient),
        name.slack    = as.character(bm$name),
        match.score   = bm$score,
        match.quality = match_quality(bm$score),
        n.items       = nrow(cur.col.relevant),
        include       = TRUE,
        message.head  = as.character(slack.message_head),
        message.body  = as.character(slack.message_body)
      )
      
    }
    
    
    variables$final.list<-output.list
    variables$final.list
    return(output.list)
  })
  
  # ---- Nachrichten-Vorschau (ersetzt den frueheren JSON-Editor) ------------
  # Pro Empfaenger: Treffer-Guete, korrigierbarer Slack-Empfaenger, Senden-Schalter
  # und lesbare Vorschau (reagiert auf das Format).
  output$messages_ui <- renderUI({
    fl <- variables$final.list
    if (is_empty(fl)) {
      return(div(class = "text-muted text-center py-3",
                 img(src = "mascot/duo.webp", alt = "Agenda und Ping",
                     style = "max-width:320px;width:100%;"),
                 div(class = "mt-2",
                     "Noch keine Nachrichten erstellt. Datenquelle laden und auf \u201eNachrichten erstellen\u201c klicken \u2013 Agenda plant, Ping stellt zu.")))
    }
    all.users <- sort(unique(as.character(ws$user[, real_name])))
    cards <- lapply(seq_along(fl), function(i) {
      e <- fl[[i]]
      # Auswahl beibehalten (isolate), damit ein Re-Render Korrekturen nicht zuruecksetzt
      sel <- or_default(isolate(input[[paste0("slackpick_", i)]]), e$name.slack)
      inc <- isolate(input[[paste0("include_", i)]])
      if (is.null(inc)) inc <- isTRUE(e$include)
      badge <- switch(e$match.quality,
                      good = span(class = "badge bg-success", "Sicher"),
                      weak = span(class = "badge bg-warning text-dark", "Unsicher"),
                      poor = span(class = "badge bg-danger", "Kein guter Treffer"),
                      span(class = "badge bg-secondary", "?"))
      empty.badge <- if (isTRUE(e$n.items == 0))
        span(class = "badge bg-secondary ms-1", "Leerer Zeitplan") else NULL
      preview.txt <- paste(c(e$message.head, e$message.body), collapse = "\n")
      card(
        class = "mb-2",
        card_body(
          div(class = "d-flex justify-content-between align-items-start gap-2 flex-wrap tmk-badges",
              div(
                div(class = "fw-semibold", e$name.excel),
                div(class = "small text-muted",
                    paste0("Bester Treffer: ", e$name.slack,
                           "  \u00b7  ", round(e$match.score * 100), "% \u00c4hnlichkeit"))
              ),
              div(badge, empty.badge)
          ),
          layout_columns(
            col_widths = c(8, 4), class = "mt-2 align-items-end",
            selectizeInput(paste0("slackpick_", i), "Slack-Empf\u00e4nger",
                           choices = all.users, selected = sel,
                           options = list(dropdownParent = "body")),
            div(class = "pb-2",
                checkboxInput(paste0("include_", i), "Senden", value = inc))
          ),
          tags$pre(class = "tmk-msg", preview.txt)
        )
      )
    })
    tagList(cards)
  })

  # "Leere Zeitplaene ausschliessen": Senden-Haken der leeren auf FALSE
  observeEvent(input$exclude_empty, {
    fl <- variables$final.list
    for (i in seq_along(fl)) {
      if (isTRUE(fl[[i]]$n.items == 0)) {
        updateCheckboxInput(session, paste0("include_", i), value = FALSE)
      }
    }
  })
  observe({
    fl <- variables$final.list
    has.empty <- !is_empty(fl) &&
      any(vapply(fl, function(e) isTRUE(e$n.items == 0), logical(1)))
    shinyjs::toggleState("exclude_empty", condition = has.empty)
  })

  # Slack-Daten (User) neu laden, ohne den Workspace zu wechseln
  observeEvent(input$refresh_slack, {
    if (is.null(ws$token) || !nzchar(ws$token)) {
      slack.status.message$msg <- slack.status()
      return(invisible(NULL))
    }
    cur.status <- slack_auth_test(ws$token)
    if (isTRUE(cur.status$ok)) {
      progress <- shiny::Progress$new()
      progress$set(message = "Slack-Daten werden aktualisiert", value = 0.5)
      try({
        ws$connected <- TRUE
        ws$team      <- cur.status$team %||% ws$team
        ws$user_name <- cur.status$user %||% ws$user_name
        ws$user      <- slack_fetch_users(ws$token)
        ws$channels  <- slack_fetch_channels(ws$token)
        ws$age       <- format(Sys.time(), format = "%A, %d. %B %Y %H:%M:%S")
        # Dropdown neu befuellen, aktuelle Auswahl wenn moeglich behalten
        ch <- ws$channels
        keep <- isolate(ws$test.channel)
        if (nrow(ch) > 0) {
          choices <- stats::setNames(ch$id, paste0("#", ch$name))
          choices <- c(c("Bitte Test-Channel w\u00e4hlen" = ""), choices)
        } else {
          choices <- c("Keine Channels gefunden (Bot einladen)" = "")
        }
        sel <- if (!is.null(keep) && keep %in% ch$id) keep else ""
        updateSelectizeInput(session, "test_channel_select",
                             choices = choices, selected = sel)
        ws$test.channel <- sel
      }, silent = TRUE)
      progress$close()
    } else {
      ws$connected <- FALSE
    }
    slack.status.message$msg <- slack.status()
  })

  # ---- Versand ------------------------------------------------------------
  # Indizes der zu sendenden Eintraege (Senden-Haken aktiv)
  included_idx <- function() {
    fl <- variables$final.list
    if (is_empty(fl)) return(integer(0))
    which(vapply(seq_along(fl), function(i) {
      inc <- input[[paste0("include_", i)]]
      if (is.null(inc)) isTRUE(fl[[i]]$include) else isTRUE(inc)
    }, logical(1)))
  }
  # Aktuell gewaehlter Slack-Empfaenger (Korrektur oder bester Treffer)
  chosen_recipient <- function(i) {
    or_default(input[[paste0("slackpick_", i)]], variables$final.list[[i]]$name.slack)
  }

  # Bestaetigungs-Dialog bei ECHTEM Versand (Test-Schalter aus)
  confirm_send_modal <- function() {
    fl  <- variables$final.list
    idx <- included_idx()
    sub <- fl[idx]
    qual <- vapply(sub, function(e) e$match.quality, character(1))
    g <- sum(qual == "good"); w <- sum(qual == "weak"); p <- sum(qual == "poor")
    empt <- sum(vapply(sub, function(e) isTRUE(e$n.items == 0), logical(1)))
    modalDialog(
      title = "Echte Nachrichten versenden?",
      p(strong(length(idx)), " Nachricht(en) gehen an echte Slack-User \u2013 nicht an den Test-Channel."),
      tags$ul(
        tags$li(paste0(g, " sichere Treffer")),
        tags$li(paste0(w, " unsichere Treffer")),
        tags$li(paste0(p, " ohne guten Treffer")),
        tags$li(paste0(empt, " mit leerem Zeitplan"))
      ),
      if (p > 0) div(class = "alert alert-warning mb-0",
                     "Es gibt Empf\u00e4nger ohne guten Namens-Treffer. Bitte oben pr\u00fcfen \u2013 diese k\u00f6nnten an die falsche Person gehen."),
      footer = tagList(
        modalButton("Abbrechen"),
        actionButton("confirm_send", "Senden best\u00e4tigen", class = "btn-danger")
      ),
      easyClose = FALSE
    )
  }

  # Eigentlicher Versand
  do_send <- function() {
    fl  <- variables$final.list
    idx <- included_idx()
    if (length(idx) == 0) {
      slack.output.message$msg <- "Es sind keine Empf\u00e4nger zum Senden ausgew\u00e4hlt."
      return(invisible(NULL))
    }
    if (is.null(ws$token) || !nzchar(ws$token) || !isTRUE(ws$connected)) {
      slack.output.message$msg <- "Kein Slack-Workspace verbunden. Bitte zuerst \u00fcber \u201eWorkspace wechseln\u201c verbinden."
      return(invisible(NULL))
    }
    # Testversand nur moeglich, wenn ein Test-Channel gewaehlt wurde
    if (isTRUE(input$test) && (is.null(ws$test.channel) || !nzchar(ws$test.channel))) {
      slack.output.message$msg <- "Kein Test-Channel gew\u00e4hlt. Bitte oben einen Test-Channel ausw\u00e4hlen oder den Test-Schalter ausschalten, um an echte User zu senden."
      return(invisible(NULL))
    }
    errs <- character(0)
    n.sent <- 0L
    progress <- shiny::Progress$new()
    progress$set(message = "Sende Nachricht", value = 0)
    on.exit(progress$close())
    for (k in seq_along(idx)) {
      i <- idx[k]
      cur.entry <- fl[[i]]
      chosen <- chosen_recipient(i)
      slack.user.id <- ws$user[real_name == chosen, id][1]
      if (isTRUE(input$test)) slack.user.id <- ws$test.channel
      slack.message <- paste(c(cur.entry$message.head, cur.entry$message.body), collapse = "\n")
      progress$inc(1 / length(idx),
                   detail = paste0("Verschicke ", k, " von ", length(idx), " f\u00fcr ", chosen))
      cur.payload <- slack_post_message(token = ws$token, channel = slack.user.id, text = slack.message)
      n.sent <- n.sent + 1L
      if (!isTRUE(cur.payload[['ok']])) errs <- c(errs, chosen)
    }
    # Lokale Zeit (Europe/Berlin) statt externer API
    cur.time <- format(Sys.time(), "%H:%M:%S", tz = "Europe/Berlin")
    if (length(errs) > 0) {
      slack.output.message$msg <- paste0(
        "Es gab gerade ", cur.time, " einen Fehler beim Versenden von ", length(errs),
        " Nachricht(en) (", paste(errs, collapse = ", "), "). Die \u00fcbrigen ",
        n.sent - length(errs), " wurden versendet.")
    } else if (cur.time > "23:00:00" || cur.time < "06:00:00") {
      slack.output.message$msg <- paste0(
        "Herzlichen Gl\u00fcckwunsch, Ping hat nun (", cur.time, ") ", n.sent,
        " Zeitpl\u00e4ne zugestellt. Jetzt darfst du beruhigt ins Bett gehen :)")
    } else if (cur.time > "20:00:00") {
      slack.output.message$msg <- paste0(
        "Herzlichen Gl\u00fcckwunsch, Ping hat nun (", cur.time, ") ", n.sent,
        " Zeitpl\u00e4ne zugestellt. Jetzt hast du dir ein Bier verdient.")
    } else {
      slack.output.message$msg <- paste0(
        "Herzlichen Gl\u00fcckwunsch, Ping hat nun (", cur.time, ") ", n.sent,
        " Zeitpl\u00e4ne zugestellt.")
    }
  }

  # Klick auf "Versenden": Test -> direkt, echt -> erst Bestaetigung
  observeEvent(input$slack.send, {
    if (isTRUE(input$test)) {
      do_send()
    } else {
      showModal(confirm_send_modal())
    }
  })
  observeEvent(input$confirm_send, {
    removeModal()
    do_send()
  })

  #Hier wird die Return-Nachricht gerendert
  output$slack.output<-renderText({
    slack.output.message$msg
  })
}

# Run the application 
shinyApp(ui = ui, server = server)

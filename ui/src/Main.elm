port module Main exposing (main)

import Browser
import Flowers.Brand as Brand
import Flowers.Button as Button
import Flowers.LetterCard as LetterCard
import Flowers.SectionNav as SectionNav
import Flowers.TopBar as TopBar
import Html exposing (Html, code, div, h2, p, span, table, tbody, td, text, th, thead, tr)
import Html.Attributes exposing (class, classList, attribute)
import Html.Events exposing (onClick)
import Http
import Process
import Status exposing (Activity, File, Folder, Status)
import Task
import Time



-- PORTS


port copyText : String -> Cmd msg


port setTheme : String -> Cmd msg



-- MODEL


type Section
    = Garden
    | Files
    | Activity


type alias Model =
    { status : Maybe Status
    , error : Maybe String
    , section : Section
    , dark : Bool
    , copied : Maybe String
    , zone : Time.Zone
    }


type Msg
    = GotStatus (Result Http.Error Status)
    | Tick
    | Show Section
    | ToggleTheme
    | Copy String String
    | ClearCopied
    | GotZone Time.Zone


main : Program () Model Msg
main =
    Browser.element
        { init = init
        , update = update
        , view = view
        , subscriptions = subscriptions
        }


init : () -> ( Model, Cmd Msg )
init _ =
    ( { status = Nothing
      , error = Nothing
      , section = Garden
      , dark = False
      , copied = Nothing
      , zone = Time.utc
      }
    , Cmd.batch [ fetchStatus, Task.perform GotZone Time.here, setTheme "light" ]
    )


subscriptions : Model -> Sub Msg
subscriptions _ =
    Sub.none



-- UPDATE


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        GotStatus (Ok status) ->
            ( { model | status = Just status, error = Nothing }
            , scheduleTick
            )

        GotStatus (Err _) ->
            ( { model | error = Just "The local status page could not refresh just now." }
            , scheduleTick
            )

        Tick ->
            ( model, fetchStatus )

        Show section ->
            ( { model | section = section }, Cmd.none )

        ToggleTheme ->
            let
                dark =
                    not model.dark
            in
            ( { model | dark = dark }
            , setTheme
                (if dark then
                    "dark"

                 else
                    "light"
                )
            )

        Copy key value ->
            ( { model | copied = Just key }
            , Cmd.batch [ copyText value, scheduleClearCopied ]
            )

        ClearCopied ->
            ( { model | copied = Nothing }, Cmd.none )

        GotZone zone ->
            ( { model | zone = zone }, Cmd.none )


fetchStatus : Cmd Msg
fetchStatus =
    Http.get
        { url = "/api/status"
        , expect = Http.expectJson GotStatus Status.decoder
        }


scheduleTick : Cmd Msg
scheduleTick =
    Process.sleep 2000 |> Task.perform (\_ -> Tick)


scheduleClearCopied : Cmd Msg
scheduleClearCopied =
    Process.sleep 2000 |> Task.perform (\_ -> ClearCopied)



-- VIEW


view : Model -> Html Msg
view model =
    div [ class "app" ]
        [ topBar model
        , case model.error of
            Just message ->
                div [ class "notice notice-error" ] [ text message ]

            Nothing ->
                text ""
        , case model.status of
            Nothing ->
                div [ class "boot" ]
                    [ p [ class "quiet" ] [ text "Listening for the first status pulse…" ] ]

            Just status ->
                viewSection model status
        ]


topBar : Model -> Html Msg
topBar model =
    TopBar.view []
        [ Brand.view
            { onPress = Show Garden
            , mark = span [ class "sync-mark", attribute "aria-hidden" "true" ] []
            , kicker = "Ophelia's"
            , title = "Synchronator"
            }
        , SectionNav.bar [ attribute "aria-label" "Dashboard sections" ]
            [ navTab "Garden" Garden model.section
            , navTab "Files" Files model.section
            , navTab "Activity" Activity model.section
            ]
        , Button.theme { dark = model.dark, onPress = ToggleTheme }
        ]


navTab : String -> Section -> Section -> Html Msg
navTab label section current =
    SectionNav.tab
        { label = label
        , short = Nothing
        , current = section == current
        , attrs = [ onClick (Show section) ]
        }


viewSection : Model -> Status -> Html Msg
viewSection model status =
    case model.section of
        Garden ->
            div [ class "stack" ]
                [ statusPills status
                , peerCard status
                , veilidCard model status
                , folderGarden model status
                ]

        Files ->
            filesSection model status

        Activity ->
            activityCard model status


multiFolder : Status -> Bool
multiFolder status =
    List.length status.folders > 1


statusPills : Status -> Html Msg
statusPills status =
    div [ class "chips" ]
        [ pill (modeLabel status) "sage"
        , pill ("Veilid " ++ veilidLabel status) (attachedTone status)
        , pill ("DHT " ++ status.veilid.dhtStatus) "lavender"
        , pill
            (if status.veilid.routeReady then
                "Route ready"

             else
                "Route pending"
            )
            (if status.veilid.routeReady then
                "sage"

             else
                "honey"
            )
        , if multiFolder status then
            pill (String.fromInt (List.length status.folders) ++ " folders") "lavender"

          else
            text ""
        ]


pill : String -> String -> Html Msg
pill label tone =
    span [ class ("pill pill-" ++ tone) ] [ text label ]


modeLabel : Status -> String
modeLabel status =
    if multiFolder status || status.mode == "multi" then
        "Multi-folder peer"

    else if status.mode == "share" then
        "Sharing"

    else
        "Joining"


folderModeLabel : Folder -> String
folderModeLabel folder =
    if folder.mode == "share" then
        "Sharing"

    else
        "Joining"


veilidLabel : Status -> String
veilidLabel status =
    if status.veilid.attached then
        if String.isEmpty status.veilid.state then
            "attached"

        else
            status.veilid.state

    else
        "attaching"


attachedTone : Status -> String
attachedTone status =
    if status.veilid.attached then
        "sage"

    else
        "honey"


peerCard : Status -> Html Msg
peerCard status =
    div [ class "card" ]
        [ h2 [] [ text "This peer" ]
        , p [ class "meta" ] [ text ("Mode: " ++ modeLabel status) ]
        , if multiFolder status then
            p [ class "meta" ]
                [ text
                    ("Folders: "
                        ++ String.join ", " (List.map .name status.folders)
                    )
                ]

          else
            div []
                [ p [ class "meta" ] [ text ("Access: " ++ emptyDash status.access) ]
                , p [ class "eyebrow" ] [ text "Folder" ]
                , code [ class "mono" ] [ text status.folder ]
                ]
        ]


veilidCard : Model -> Status -> Html Msg
veilidCard model status =
    div [ class "card" ]
        [ h2 [] [ text "Veilid and DHT" ]
        , p [ class "meta" ] [ text ("Attachment: " ++ veilidLabel status) ]
        , p [ class "meta" ]
            [ text
                ("Public internet: "
                    ++ (if status.veilid.publicInternetReady then
                            "ready"

                        else
                            "waiting"
                       )
                )
            ]
        , p [ class "meta" ]
            [ text
                ("Private route: "
                    ++ (if status.veilid.routeReady then
                            String.fromInt status.veilid.routeBytes ++ " bytes"

                        else
                            "not ready"
                       )
                )
            ]
        , p [ class "meta" ] [ text ("DHT record: " ++ status.veilid.dhtStatus) ]
        , p [ class "meta" ]
            [ text
                ("Last publish: "
                    ++ Maybe.withDefault "—" (Maybe.map (formatTime model.zone) status.veilid.dhtPublishedAt)
                )
            ]
        , code [ class "mono" ]
            [ text (Maybe.withDefault "No DHT record on this peer yet." status.veilid.dhtRecord) ]
        ]


folderGarden : Model -> Status -> Html Msg
folderGarden model status =
    if multiFolder status then
        div [ class "stack" ] (List.map (folderCard model) status.folders)

    else
        sturdyrefCards model status


folderCard : Model -> Folder -> Html Msg
folderCard model folder =
    div [ class "card folder-card" ]
        [ div [ class "folder-head" ]
            [ h2 [] [ text folder.name ]
            , span [ class "pill pill-sage" ] [ text (folderModeLabel folder) ]
            ]
        , p [ class "meta" ] [ text ("Access: " ++ emptyDash folder.access) ]
        , p [ class "eyebrow" ] [ text "Path" ]
        , code [ class "mono" ] [ text folder.path ]
        , folderSturdyrefs model folder
        ]


folderSturdyrefs : Model -> Folder -> Html Msg
folderSturdyrefs model folder =
    if folder.mode == "share" then
        div [ class "stack folder-refs" ]
            [ sturdyrefCard model "Read-only" (folder.id ++ ":read-only") folder.sturdyrefs.readOnly
            , sturdyrefCard model "Read-write" (folder.id ++ ":read-write") folder.sturdyrefs.readWrite
            ]

    else
        div [ class "stack folder-refs" ]
            [ sturdyrefCard model "Connected sturdyref" (folder.id ++ ":connected") folder.sturdyrefs.connected
            ]


sturdyrefCards : Model -> Status -> Html Msg
sturdyrefCards model status =
    if status.mode == "share" then
        div [ class "stack" ]
            [ sturdyrefCard model "Read-only" "read-only" status.sturdyrefs.readOnly
            , sturdyrefCard model "Read-write" "read-write" status.sturdyrefs.readWrite
            ]

    else
        div [ class "stack" ]
            [ sturdyrefCard model "Connected sturdyref" "connected" status.sturdyrefs.connected
            , div [ class "card" ]
                [ p [ class "meta" ]
                    [ text
                        ("Access mode: "
                            ++ emptyDash (Maybe.withDefault status.access status.sturdyrefs.accessMode)
                        )
                    ]
                ]
            ]


sturdyrefCard : Model -> String -> String -> Maybe String -> Html Msg
sturdyrefCard model label key maybeRef =
    case maybeRef of
        Nothing ->
            text ""

        Just sturdyref ->
            LetterCard.view [ class "sref-card" ]
                [ p [ class "eyebrow" ] [ text label ]
                , code [ class "mono" ] [ text sturdyref ]
                , div [ class "row" ]
                    [ Button.view Button.Ghost
                        [ onClick (Copy key sturdyref) ]
                        [ text
                            (if model.copied == Just key then
                                "Copied!"

                             else
                                "Copy"
                            )
                        ]
                    ]
                ]


filesSection : Model -> Status -> Html Msg
filesSection model status =
    if multiFolder status then
        div [ class "stack" ] (List.map (folderFilesCard model) status.folders)

    else
        filesCard model status


folderFilesCard : Model -> Folder -> Html Msg
folderFilesCard model folder =
    div [ class "card" ]
        [ h2 [] [ text (folder.name ++ " files") ]
        , p [ class "meta" ] [ text (folderModeLabel folder ++ " · " ++ folder.path) ]
        , fileTable model folder.files
        ]


filesCard : Model -> Status -> Html Msg
filesCard model status =
    div [ class "card" ]
        [ h2 [] [ text "Synced files" ]
        , fileTable model status.files
        ]


fileTable : Model -> List File -> Html Msg
fileTable model files =
    if List.isEmpty files then
        p [ class "empty" ] [ text "No files yet. This folder is waiting for the first notes to arrive." ]

    else
        table [ class "file-table" ]
            [ thead []
                [ tr []
                    [ th [] [ text "Path" ]
                    , th [] [ text "Size" ]
                    , th [] [ text "Modified" ]
                    , th [] [ text "Hash" ]
                    ]
                ]
            , tbody [] (List.map (fileRow model) files)
            ]


fileRow : Model -> File -> Html Msg
fileRow model file =
    tr [ classList [ ( "conflict", file.conflict ) ] ]
        [ td []
            [ text file.path
            , if file.conflict then
                span [ class "conflict-note" ] [ text " · conflict copy" ]

              else
                text ""
            ]
        , td [] [ text (formatSize file.size) ]
        , td [] [ text (formatTime model.zone file.mtime) ]
        , td [ class "mono" ] [ text (shortHash file.sha256) ]
        ]


activityCard : Model -> Status -> Html Msg
activityCard model status =
    div [ class "card" ]
        [ h2 [] [ text "Recent activity" ]
        , if List.isEmpty status.activity then
            p [ class "empty" ] [ text "No sync events yet. The garden is still." ]

          else
            div [ class "log" ] (List.map (activityRow model status) status.activity)
        ]


activityRow : Model -> Status -> Activity -> Html Msg
activityRow model status event =
    p []
        [ span [ class "kind" ] [ text event.kind ]
        , case event.folder of
            Just folderId ->
                if multiFolder status then
                    span [ class "folder-tag" ] [ text (folderName status folderId) ]

                else
                    text ""

            Nothing ->
                text ""
        , text (" " ++ event.message)
        , span [ class "when" ] [ text (" · " ++ formatTime model.zone event.time) ]
        ]


folderName : Status -> String -> String
folderName status folderId =
    status.folders
        |> List.filter (\folder -> folder.id == folderId)
        |> List.head
        |> Maybe.map .name
        |> Maybe.withDefault folderId


emptyDash : String -> String
emptyDash value =
    if String.isEmpty value then
        "—"

    else
        value


formatSize : Int -> String
formatSize bytes =
    if bytes < 1024 then
        String.fromInt bytes ++ " B"

    else if bytes < 1024 * 1024 then
        String.fromFloat (toFloat bytes / 1024) ++ " KB"

    else
        String.fromFloat (toFloat bytes / (1024 * 1024)) ++ " MB"


shortHash : String -> String
shortHash hash =
    String.left 8 hash


formatTime : Time.Zone -> Int -> String
formatTime zone seconds =
    let
        posix =
            Time.millisToPosix (seconds * 1000)
    in
    String.fromInt (Time.toYear zone posix)
        ++ "-"
        ++ pad (monthNumber (Time.toMonth zone posix))
        ++ "-"
        ++ pad (Time.toDay zone posix)
        ++ " "
        ++ pad (Time.toHour zone posix)
        ++ ":"
        ++ pad (Time.toMinute zone posix)


monthNumber : Time.Month -> Int
monthNumber month =
    case month of
        Time.Jan ->
            1

        Time.Feb ->
            2

        Time.Mar ->
            3

        Time.Apr ->
            4

        Time.May ->
            5

        Time.Jun ->
            6

        Time.Jul ->
            7

        Time.Aug ->
            8

        Time.Sep ->
            9

        Time.Oct ->
            10

        Time.Nov ->
            11

        Time.Dec ->
            12


pad : Int -> String
pad n =
    if n < 10 then
        "0" ++ String.fromInt n

    else
        String.fromInt n

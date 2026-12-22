module Status exposing
    ( Activity
    , File
    , Folder
    , Status
    , Sturdyrefs
    , Veilid
    , decoder
    )

import Json.Decode as Decode exposing (Decoder)


type alias Status =
    { mode : String
    , folder : String
    , access : String
    , veilid : Veilid
    , sturdyrefs : Sturdyrefs
    , files : List File
    , folders : List Folder
    , activity : List Activity
    }


type alias Folder =
    { id : String
    , name : String
    , mode : String
    , path : String
    , access : String
    , sturdyrefs : Sturdyrefs
    , files : List File
    , activity : List Activity
    }


type alias Veilid =
    { attached : Bool
    , state : String
    , publicInternetReady : Bool
    , routeReady : Bool
    , routeBytes : Int
    , dhtRecord : Maybe String
    , dhtPublished : Bool
    , dhtPublishedAt : Maybe Int
    , dhtStatus : String
    }


type alias Sturdyrefs =
    { readOnly : Maybe String
    , readWrite : Maybe String
    , connected : Maybe String
    , accessMode : Maybe String
    }


type alias File =
    { path : String
    , size : Int
    , mtime : Int
    , sha256 : String
    , conflict : Bool
    }


type alias Activity =
    { time : Int
    , kind : String
    , message : String
    , folder : Maybe String
    }


decoder : Decoder Status
decoder =
    Decode.map8 Status
        (Decode.field "mode" stringOrEmpty)
        (Decode.field "folder" stringOrEmpty)
        (Decode.field "access" stringOrEmpty)
        (Decode.field "veilid" veilidDecoder)
        (Decode.field "sturdyrefs" sturdyrefsDecoder)
        (Decode.field "files" (Decode.list fileDecoder))
        (Decode.oneOf
            [ Decode.field "folders" (Decode.list folderDecoder)
            , Decode.succeed []
            ]
        )
        (Decode.field "activity" (Decode.list activityDecoder))
        |> Decode.andThen withFallbackFolder


withFallbackFolder : Status -> Decoder Status
withFallbackFolder status =
    if List.isEmpty status.folders then
        Decode.succeed
            { status
                | folders =
                    [ { id = "default"
                      , name = fallbackName status.folder
                      , mode = status.mode
                      , path = status.folder
                      , access = status.access
                      , sturdyrefs = status.sturdyrefs
                      , files = status.files
                      , activity = status.activity
                      }
                    ]
            }

    else
        Decode.succeed status


fallbackName : String -> String
fallbackName path =
    case List.reverse (String.split "/" path) of
        first :: _ ->
            if String.isEmpty first then
                "Folder"

            else
                first

        [] ->
            "Folder"


folderDecoder : Decoder Folder
folderDecoder =
    Decode.map8 Folder
        (Decode.field "id" stringOrEmpty)
        (Decode.field "name" stringOrEmpty)
        (Decode.field "mode" stringOrEmpty)
        (Decode.field "path" stringOrEmpty)
        (Decode.field "access" stringOrEmpty)
        (Decode.field "sturdyrefs" sturdyrefsDecoder)
        (Decode.oneOf
            [ Decode.field "files" (Decode.list fileDecoder)
            , Decode.succeed []
            ]
        )
        (Decode.oneOf
            [ Decode.field "activity" (Decode.list activityDecoder)
            , Decode.succeed []
            ]
        )


veilidDecoder : Decoder Veilid
veilidDecoder =
    Decode.map8
        (\attached state publicInternetReady routeReady routeBytes dhtRecord dhtPublished rest ->
            Veilid attached state publicInternetReady routeReady routeBytes dhtRecord dhtPublished rest.publishedAt rest.dhtStatus
        )
        (Decode.field "attached" Decode.bool)
        (Decode.field "state" stringOrEmpty)
        (Decode.field "public_internet_ready" Decode.bool)
        (Decode.field "route_ready" Decode.bool)
        (Decode.field "route_bytes" Decode.int)
        (Decode.field "dht_record" (Decode.nullable Decode.string))
        (Decode.field "dht_published" Decode.bool)
        (Decode.map2 (\publishedAt dhtStatus -> { publishedAt = publishedAt, dhtStatus = dhtStatus })
            (Decode.field "dht_published_at" (Decode.nullable Decode.int))
            (Decode.maybe (Decode.field "dht_status" Decode.string)
                |> Decode.map (Maybe.withDefault "idle")
            )
        )


sturdyrefsDecoder : Decoder Sturdyrefs
sturdyrefsDecoder =
    Decode.map4 Sturdyrefs
        (Decode.field "read_only" (Decode.nullable Decode.string))
        (Decode.field "read_write" (Decode.nullable Decode.string))
        (Decode.field "connected" (Decode.nullable Decode.string))
        (Decode.field "access_mode" (Decode.nullable Decode.string))


fileDecoder : Decoder File
fileDecoder =
    Decode.map5 File
        (Decode.field "path" Decode.string)
        (Decode.field "size" Decode.int)
        (Decode.field "mtime" Decode.int)
        (Decode.field "sha256" Decode.string)
        (Decode.field "conflict" Decode.bool)


activityDecoder : Decoder Activity
activityDecoder =
    Decode.map4 Activity
        (Decode.field "time" Decode.int)
        (Decode.field "kind" Decode.string)
        (Decode.field "message" Decode.string)
        (Decode.oneOf
            [ Decode.field "folder" (Decode.nullable Decode.string)
            , Decode.succeed Nothing
            ]
        )


stringOrEmpty : Decoder String
stringOrEmpty =
    Decode.nullable Decode.string
        |> Decode.map (Maybe.withDefault "")

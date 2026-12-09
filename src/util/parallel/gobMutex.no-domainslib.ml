type state = NoOp
type t = state

let create () = NoOp 
let unlock _ = ()
let lock _ = ()
let try_lock _ = true

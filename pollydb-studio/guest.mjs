// The entry is fixed by the Workbench engine, never selected by an HTTP header.
import { serve } from "./main.mjs";
export default function guest(ctx) { return serve(ctx,true); }

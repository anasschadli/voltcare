/**
 * Receives the charger telemetry published by the MQTT gateway (ENSA-18).
 * All the work is in BorneTelemetrieHandler.
 */
trigger BorneTelemetrieTrigger on Borne_Telemetrie__e(after insert) {
    BorneTelemetrieHandler.handle(Trigger.new);
}

import { redact, redactObject } from "./redact-credentials.js";

export default class CredentialReporter {
  onStepBegin(test, result, step) {
    step.title = redact(step.title);
    step.subtitle = redact(step.subtitle);
    redactObject(step.params);
  }

  onStepEnd(test, result, step) {
    redactObject(step.error);
  }

  onTestEnd(test, result) {
    redactObject(result.errors);
    for (const stream of [result.stdout, result.stderr]) {
      for (let index = 0; index < stream.length; index++) {
        const chunk = stream[index];
        stream[index] = Buffer.isBuffer(chunk)
          ? Buffer.from(redact(chunk.toString("utf8")))
          : redact(chunk);
      }
    }
  }

  onError(error) {
    redactObject(error);
  }

  printsToStdio() {
    return false;
  }
}

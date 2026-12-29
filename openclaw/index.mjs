import { registerAgentCopy } from "./agent-copy.mjs";
import { resolveAgentDir } from "openclaw/plugin-sdk/agent-scope-runtime";
import { ensureAuthProfileStoreForLocalUpdateAsync, updateAuthProfileStoreWithLock } from "openclaw/plugin-sdk/provider-auth";
import { appendSessionTranscriptMessagesByIdentity, readVisibleSessionTranscriptMessageEntries } from "openclaw/plugin-sdk/session-transcript-runtime";
import { registerAdministration } from "./administration.mjs";
import { registerPreferences } from "./preferences.mjs";
import { listAgentIds, resolveDefaultAgentId } from "openclaw/plugin-sdk/agent-scope-runtime";
import { resolveAgentRunLifecycleTerminalFacts } from "openclaw/plugin-sdk/agent-lifecycle";
import { getGatewayRequestAuthorityV1 } from "openclaw/plugin-sdk/gateway-request-authority";
import { readRecentUserAssistantTextForSession } from "openclaw/plugin-sdk/session-store-runtime";
import { dispatchGatewayMethod } from "openclaw/plugin-sdk/gateway-method-runtime";
import { registerRooms } from "./rooms.mjs";
import { register, eligible } from "./runtime.mjs";

export default {
  id: "bighelp",
  name: "Bighelp",
  register(api) {
    const gateway = { authority: getGatewayRequestAuthorityV1, dispatch: dispatchGatewayMethod };
    registerAdministration(api, gateway);
    registerPreferences(api, gateway);
    registerAgentCopy(api, { ...gateway, eligible, resolveAgentDir, ensureAuthProfileStoreForLocalUpdateAsync,
      updateAuthProfileStoreWithLock, appendSessionTranscriptMessagesByIdentity, readVisibleSessionTranscriptMessageEntries });
    registerRooms(api, {
      authority: getGatewayRequestAuthorityV1, dispatch: dispatchGatewayMethod,
    });
    register(api, {
      listAgentIds, resolveDefaultAgentId,
      authority: getGatewayRequestAuthorityV1,
      history: readRecentUserAssistantTextForSession,
      outcome: resolveAgentRunLifecycleTerminalFacts,
      dispatch: dispatchGatewayMethod, append: appendSessionTranscriptMessagesByIdentity,
    });
  },
};

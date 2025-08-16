# **Automate SCA Playbooks for Linux and macOS**

## **Description**

Automate the execution of Security Configuration Assessment (SCA) scans on **Linux** and **macOS** endpoints using scripts.

The automation should:

- Trigger SCA scans.
- Apply available fixes when applicable.
- Log the process with proper levels (INFO, SUCCESS, WARNING, ERROR).
- Test the applied fixes to ensure compliance is achieved.

This will help enforce configuration hardening and maintain compliance across managed endpoints while following **Wazuh** and **general scripting best practices**.

---

## **Objectives**

1. Trigger SCA scans using appropriate wazuh commands or API cal
2. **Apply Fixes**
    - Automatically apply relevant fixes where applicable.
    - Provide **informational messages** describing each step.
    - Show **success messages** upon correct application.
    - Display **warnings** if partial or risky changes occur.
3. **Test Fixes**
    - Include a `validation`  function
    - Compare results before and after remediation.
    - Log all changes and outcomes.
4. **Logging**
    - Implement logging with different levels:
        - **INFO**: Steps being performed.
        - **SUCCESS**: Completed actions.
        - **WARNING**: Potential issues or partial fixes.
        - **ERROR**: Failed operations.
    - Store logs locally and/or send them to Wazuh Manager.

---

## **Acceptance Criteria**

- [ ]  Script can run on **Linux** and **macOS**.
- [ ]  Script can trigger SCA scans for specified policies.
- [ ]  Script can apply relevant fixes automatically.
- [ ]  Logging follows best practices with clear INFO, SUCCESS, WARNING, and ERROR messages.
- [ ]  Script can verify that fixes are effective by re-running the scan.
- [ ]  All actions and results are logged for audit purposes.

---

## **References**

- [Wazuh SCA Documentation](https://documentation.wazuh.com/current/user-manual/capabilities/sec-config-assessment/index.html)
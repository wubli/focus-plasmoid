import QtQuick
import QtQuick.Layouts
import org.kde.kcmutils as KCMUtils
import org.kde.kirigamiaddons.formcard as FormCard

// How sessions begin and end, and what counts as one worth recording. Split out of the old
// General page.
KCMUtils.SimpleKCM {
    id: root

    property alias cfg_autostart: autostart.checked
    property alias cfg_do_not_disturb_enabled: do_not_disturb_enabled.checked
    property alias cfg_break_pause_media_enabled: break_pause_media_enabled.checked
    property alias cfg_timer_auto_focus_enabled: timer_auto_focus_enabled.checked
    property alias cfg_timer_auto_pause_enabled: timer_auto_pause_enabled.checked
    property alias cfg_min_session_minutes: min_session_minutes.value
    property alias cfg_workday_hours: workday_hours.value
    property alias cfg_history_sync_url: history_sync_url.text
    property alias cfg_history_sync_token: history_sync_token.text

    ColumnLayout {
        spacing: 0

        anchors {
            top: parent.top
            left: parent.left
            right: parent.right
        }

        FormCard.FormHeader {
            title: i18n("Starting and stopping")
        }

        FormCard.FormCard {
            FormCard.FormSwitchDelegate {
                id: autostart

                text: i18n("Start the timer when Plasma starts")
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormSwitchDelegate {
                id: timer_auto_focus_enabled

                text: i18n("Start the next focus session automatically")
                description: i18n("When off, a break that runs out keeps counting past its end.")
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormSwitchDelegate {
                id: timer_auto_pause_enabled

                text: i18n("Start breaks automatically")
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormSwitchDelegate {
                id: do_not_disturb_enabled

                text: i18n("Silence notifications while focusing")
                description: i18n("Suppresses other applications' notifications for the length of a focus session.")
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormSwitchDelegate {
                id: break_pause_media_enabled

                text: i18n("Pause media when a break begins")
                description: i18n("Pauses every media player on this computer when focus time ends. Phones connected through KDE Connect are left alone.")
            }
        }

        FormCard.FormHeader {
            title: i18n("What gets recorded")
        }

        FormCard.FormCard {
            FormCard.FormSpinBoxDelegate {
                id: min_session_minutes

                label: i18n("Ignore sessions shorter than")
                from: 0
                to: 120
                textFromValue: function(value, locale) {
                    return value === 0 ? i18n("Record everything") : i18n("%1 min", value);
                }
                valueFromText: function(text, locale) {
                    return parseInt(text) || from;
                }
            }

            FormCard.FormSectionText {
                text: i18n("Keeps the totals free of fragments left by switching task or skipping. Breaks are always recorded.")
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormSpinBoxDelegate {
                id: workday_hours

                label: i18n("Working day")
                from: 0
                to: 24
                textFromValue: function(value, locale) {
                    return value === 0 ? i18n("No target") : i18n("%1 h", value);
                }
                valueFromText: function(text, locale) {
                    return parseInt(text) || from;
                }
            }

            FormCard.FormSectionText {
                text: i18n("Used on the Stats page, to say how much of a working day the timer accounted for.")
            }
        }

        FormCard.FormHeader {
            title: i18n("Sync between computers")
        }

        // Opt-in: both fields are empty by default, and an empty address turns sync off.
        // The token is masked (FormPasswordFieldDelegate) and only revealed on request.
        FormCard.FormCard {
            FormCard.FormSectionText {
                text: i18n("Shares your finished sessions, including task names, with your other computers through your own server. The running timer is not synced. Leave the address empty to keep everything on this computer.")
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormTextFieldDelegate {
                id: history_sync_url

                label: i18n("Server address")
                placeholderText: "https://…/v1/history"
                inputMethodHints: Qt.ImhUrlCharactersOnly | Qt.ImhNoAutoUppercase | Qt.ImhNoPredictiveText
            }

            FormCard.FormDelegateSeparator {}

            FormCard.FormPasswordFieldDelegate {
                id: history_sync_token

                label: i18n("Access token")
            }

            FormCard.FormSectionText {
                text: i18n("Copy both values from your sync server's setup. The address must be the full HTTPS link ending in /v1/history. The token is kept in this widget's settings on this computer.")
            }
        }
    }
}

// SPDX-FileCopyrightText: Estonian Information System Authority
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "Application.h"

#include "idupdater.h"
#include "ScheduledUpdateTask.h"

#include "common/Common.h"

#include <QDateTime>
#include <QDebug>
#include <QDir>
#include <QIcon>
#include <QLocale>
#include <QLockFile>
#include <QMenu>
#include <QMessageBox>
#include <QSettings>
#include <QTranslator>
#include <QtNetwork/QNetworkProxyFactory>

#include <qt_windows.h>
#include <userenv.h>
#include <wtsapi32.h>

#include <algorithm>
#include <span>
#include <string_view>

using namespace Qt::StringLiterals;

static QString language()
{
	return QLocale().uiLanguages().first().contains("et"_L1, Qt::CaseInsensitive) ? u"et"_s : u"en"_s;
}

static bool hasVisibleDesktop()
{
	USEROBJECTFLAGS flags {};
	return GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS, &flags, sizeof(flags), nullptr) &&
		(flags.dwFlags & WSF_VISIBLE);
}

int main( int argc, char *argv[] )
{
	auto has = [args = std::span(argv, size_t(argc)).subspan(1)](std::string_view option) {
		return std::ranges::any_of(args, [option](std::string_view arg) { return arg == option; });
	};
	if(has("-help") || has("-?") || has("/?"))
		return Application(argc, argv).run();
	// The installer runs the schedule options as SYSTEM without a desktop, so keep the GUI stack out
	if(has("-status"))
		return ScheduledUpdateTask().status();
	ScheduledUpdateTask::Interval interval = ScheduledUpdateTask::UNKNOWN;
	if(has("-daily"))
		interval = ScheduledUpdateTask::DAILY;
	else if(has("-weekly"))
		interval = ScheduledUpdateTask::WEEKLY;
	else if(has("-monthly"))
		interval = ScheduledUpdateTask::MONTHLY;
	else if(has("-remove"))
		interval = ScheduledUpdateTask::REMOVED;
	if(interval != ScheduledUpdateTask::UNKNOWN)
	{
		if(ScheduledUpdateTask task; interval == ScheduledUpdateTask::REMOVED ? task.remove() : task.configure(interval))
			return 0;
		if(hasVisibleDesktop())
		{
			static const char *msg = QT_TRANSLATE_NOOP("Application",
				"Failed to set schedule, check permissions. Try again with administrator permissions.");
			QTranslator t;
			void(t.load(":/idupdater_%1.qm"_L1.arg(language())));
			QString text = t.translate("Application", msg);
			if(text.isEmpty())
				text = QString::fromLatin1(msg);
			MessageBoxW(nullptr, LPCWSTR(text.utf16()), L"ID Updater", MB_OK|MB_ICONWARNING);
		}
		return 1;
	}
	return Application( argc, argv ).run();
}



Application::Application( int &argc, char **argv )
	: QApplication(argc, argv)
{
	log.setFileName(QDir::tempPath() + u"/id-updater.log"_s);
	if( log.exists() && log.open( QFile::WriteOnly|QFile::Append ) )
		qInstallMessageHandler( msgHandler );

	auto *qt = new QTranslator(this);
	auto *t = new QTranslator(this);
	QString lang = language();
	void(qt->load(":/qtbase_%1.qm"_L1.arg(lang)));
	void(t->load(":/idupdater_%1.qm"_L1.arg(lang)));
	installTranslator( qt );
	installTranslator( t );
#ifdef NDEBUG
	setLibraryPaths({ applicationDirPath() });
#endif
	setWindowIcon(QIcon(u":/appicon.png"_s));
	setApplicationName(u"id-updater"_s);
	setApplicationVersion(u"" VERSION ""_s);
	setOrganizationDomain(u"ria.ee"_s);
	setOrganizationName(u"RIA"_s);
	setStyle(u"windowsvista"_s);
	QNetworkProxyFactory::setUseSystemConfiguration(true);
}

Application::~Application()
{
	qDebug() << "Application is quiting";
	qInstallMessageHandler(nullptr);
}

bool Application::execute(const QStringList &arguments)
{
	// http://www.codeproject.com/KB/vista-security/interaction-in-vista.aspx
	qDebug() << "ProcessStarter begin";
	QString command = QDir::toNativeSeparators(applicationFilePath()) + ' ' + arguments.join(' ');
	qDebug() << "command:" << command;

	PWTS_SESSION_INFOW sessionInfo {};
	DWORD count = 0;
	auto ret = WTSEnumerateSessionsW(WTS_CURRENT_SERVER_HANDLE, 0, 1, &sessionInfo, &count);
	qDebug() << "WTSEnumerateSessionsW" << ret << GetLastError();
	if(!ret)
		return false;

	DWORD sessionId = 0;
	for(const auto &session: std::span(sessionInfo, count))
	{
		if(session.State == WTSActive)
		{
			sessionId = session.SessionId;
			break;
		}
	}
	WTSFreeMemory(sessionInfo);
	qDebug() << "Active session ID " << sessionId;

	HANDLE currentToken {};
	ret = WTSQueryUserToken(sessionId, &currentToken);
	qDebug() << "WTSQueryUserToken" << ret << GetLastError();
	if(!ret)
		return false;

	HANDLE primaryToken {};
	ret = DuplicateTokenEx(currentToken, TOKEN_ASSIGN_PRIMARY | TOKEN_ALL_ACCESS, 0,
		SecurityImpersonation, TokenPrimary, &primaryToken);
	CloseHandle(currentToken);
	qDebug() << "DuplicateTokenEx" << ret << GetLastError();
	if(!ret)
		return false;

	qDebug() << "primaryToken handle" << primaryToken;
	if(!primaryToken)
		return false;

	void *environment {};
	ret = CreateEnvironmentBlock(&environment, primaryToken, true);
	qDebug() << "CreateEnvironmentBlock" << environment << ret <<  GetLastError();

	qDebug() << "creating as user";
	STARTUPINFO StartupInfo { sizeof(StartupInfo) };
	PROCESS_INFORMATION processInfo {};
	ret = CreateProcessAsUserW(primaryToken, nullptr, LPWSTR(command.utf16()),
		 nullptr, nullptr, false, CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
		environment, nullptr, &StartupInfo, &processInfo);
	CloseHandle(primaryToken);

	qDebug() << "CreateProcessAsUserW" << ret << "err" << GetLastError();
	qDebug() << "ProcessStarter end";
	return ret;
}

void Application::msgHandler(QtMsgType type, const QMessageLogContext &/* ctx */, const QString &msg)
{
	QFile &log = qobject_cast<Application*>(qApp)->log;
	log.write(QDateTime::currentDateTime().toString(u"yyyy-MM-dd hh:mm:ss:zzz "_s).toUtf8());
	switch( type )
	{
	case QtDebugMsg: log.write("DBG: %1\n"_L1.arg(msg).toUtf8()); break;
	case QtInfoMsg: log.write("INF: %1\n"_L1.arg(msg).toUtf8()); break;
	case QtWarningMsg: log.write("WRN: %1\n"_L1.arg(msg).toUtf8()); break;
	case QtCriticalMsg: log.write("CRI: %1\n"_L1.arg( msg).toUtf8()); break;
	case QtFatalMsg: log.write("FAT: %1\n"_L1.arg(msg).toUtf8()); abort();
	}
}

void Application::printHelp()
{
	QMessageBox::information(nullptr, u"ID Updater"_s,
		"<table><tr><td>-help</td><td>%1</td></tr>"
		"<tr><td>-autoupdate</td><td>%2</td></tr>"
		"<tr><td>-autoclose</td><td>%3</td></tr>"
		"<tr><td>-task</td><td>%4</td></tr>"
		"<tr><td colspan=\"2\">-daily|-monthly|-weekly|-remove</td></tr>"
		"<tr><td colspan=\"2\">%6</td></tr></table>"_L1.arg(
		tr("this help"),
		tr("update automatically"),
		tr("close automatically when no updates are available"),
		tr("execute subprocess to right window session under windows"),
		tr("configure scheduled task to run at given interval, or remove it")));
}

int Application::run()
{
	QStringList args = arguments();
	args.removeFirst();
	qDebug() << "Starting updater with arguments" << args;
	if(args.contains("-help"_L1) || args.contains("-?"_L1) || args.contains("/?"_L1))
	{
		printHelp();
		return 0;
	}
	if( args.contains("-task"_L1) )
	{
		args.removeAll("-task"_L1);
		args.append(u"-autoclose"_s);
		return !execute(args);
	}

	lockFile = Common::acquireInstanceLock(args);
	if(!lockFile)
		return 0;

	if(lockFile->isLocked() && !Common::startLocalServer(this, [this](const QStringList &args) {
		if(w)
			w->checkUpdates(args.contains("-autoupdate"_L1), args.contains("-autoclose"_L1));
	}))
	{
		qWarning() << "Failed to start local server";
		return 1;
	}
	w = new idupdater( this );
	w->checkUpdates(args.contains("-autoupdate"_L1), args.contains("-autoclose"_L1));

	return exec();
}

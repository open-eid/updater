// SPDX-FileCopyrightText: Estonian Information System Authority
// SPDX-License-Identifier: LGPL-2.1-or-later

#include "ScheduledUpdateTask.h"

#include <QDateTime>

#include <comutil.h>
#include <Mstask.h>
#include <Taskschd.h>

#include <algorithm>
#include <array>

#ifndef TASK_NAME
#define TASK_NAME L"id updater task"
#endif

template <class T>
struct CPtr
{
	T *d{};
	~CPtr() { if(d) d->Release(); }
	constexpr T* operator->() const { return d; }
	constexpr operator T*() const { return d; }
	constexpr T** operator&() { return &d; }
};

struct ScheduledUpdateTask::Private
{
	struct ComInit
	{
		HRESULT hr = CoInitialize(nullptr);
		~ComInit() { if(SUCCEEDED(hr)) CoUninitialize(); }
	} com;
	CPtr<ITaskService> service;
	CPtr<ITaskFolder> folder;
};



ScheduledUpdateTask::ScheduledUpdateTask()
	: d(std::make_unique<Private>())
{
	CoInitializeSecurity(nullptr, -1, nullptr, nullptr, RPC_C_AUTHN_LEVEL_PKT_PRIVACY,
		RPC_C_IMP_LEVEL_IMPERSONATE, nullptr, 0, nullptr);
	if(FAILED(CoCreateInstance(CLSID_TaskScheduler, nullptr, CLSCTX_INPROC_SERVER,
			IID_PPV_ARGS(&d->service))) ||
		FAILED(d->service->Connect({}, {}, {}, {})))
		return;
	d->service->GetFolder(_bstr_t(L"\\"), &d->folder);
}

ScheduledUpdateTask::~ScheduledUpdateTask() noexcept = default;

bool ScheduledUpdateTask::configure(ScheduledUpdateTask::Interval interval)
{
	if(!d->folder)
		return false;

	CPtr<ITaskDefinition> task;
	if( FAILED(d->service->NewTask( 0, &task )) )
		return false;

	if(CPtr<ITaskSettings> settings;
		SUCCEEDED(task->get_Settings(&settings)))
	{
		settings->put_StartWhenAvailable(VARIANT_TRUE);
		settings->put_RunOnlyIfNetworkAvailable(VARIANT_TRUE);
		settings->put_DisallowStartIfOnBatteries(VARIANT_FALSE);
		settings->put_StopIfGoingOnBatteries(VARIANT_FALSE);
		settings->put_MultipleInstances(TASK_INSTANCES_STOP_EXISTING);
	}

	CPtr<ITriggerCollection> triggerCollection;
	if( FAILED(task->get_Triggers( &triggerCollection )) )
		return false;

	QDateTime t = QDateTime::currentDateTime();
	switch( interval )
	{
	case ScheduledUpdateTask::DAILY:
	{
		CPtr<ITrigger> trigger;
		CPtr<IDailyTrigger> dailyTrigger;
		if( FAILED(triggerCollection->Create( TASK_TRIGGER_DAILY, &trigger )) ||
			FAILED(trigger->QueryInterface(&dailyTrigger)) ||
			FAILED(dailyTrigger->put_StartBoundary(_bstr_t(LPCWSTR(t.toString("yyyy-MM-ddTHH:mm:ss").utf16())))))
			return false;
		break;
	}
	case ScheduledUpdateTask::WEEKLY:
	{
		short day = 0;
		switch( t.date().dayOfWeek() )
		{
		case Qt::Monday: day = TASK_MONDAY; break;
		case Qt::Tuesday: day = TASK_TUESDAY; break;
		case Qt::Wednesday: day = TASK_WEDNESDAY; break;
		case Qt::Thursday: day = TASK_THURSDAY; break;
		case Qt::Friday: day = TASK_FRIDAY; break;
		case Qt::Saturday: day = TASK_SATURDAY; break;
		case Qt::Sunday: day = TASK_SUNDAY; break;
		default: day = TASK_MONDAY; break;
		}
		CPtr<ITrigger> trigger;
		CPtr<IWeeklyTrigger> weeklyTrigger;
		if( FAILED(triggerCollection->Create( TASK_TRIGGER_WEEKLY, &trigger )) ||
			FAILED(trigger->QueryInterface(&weeklyTrigger)) ||
			FAILED(weeklyTrigger->put_StartBoundary(_bstr_t(LPCWSTR(t.toString("yyyy-MM-ddTHH:mm:ss").utf16())))) ||
			FAILED(weeklyTrigger->put_DaysOfWeek( day )) )
			return false;
		break;
	}
	case ScheduledUpdateTask::MONTHLY:
	{
		CPtr<ITrigger> trigger;
		CPtr<IMonthlyTrigger> monthlyTrigger;
		if( FAILED(triggerCollection->Create( TASK_TRIGGER_MONTHLY, &trigger )) ||
			FAILED(trigger->QueryInterface(&monthlyTrigger)) ||
			FAILED(monthlyTrigger->put_StartBoundary(_bstr_t(LPCWSTR(t.toString("yyyy-MM-ddTHH:mm:ss").utf16())))) ||
			FAILED(monthlyTrigger->put_DaysOfMonth(1 << (std::clamp(t.date().day(), 1, 28) - 1))))
			return false;
		break;
	}
	}

	std::array<wchar_t, MAX_PATH> command {};
	if(DWORD size = GetModuleFileNameW(nullptr, command.data(), DWORD(command.size())); size == 0 || size == command.size())
		return false;
	CPtr<IActionCollection> actionCollection;
	CPtr<IAction> action;
	CPtr<IExecAction> execAction;
	CPtr<IRegisteredTask> registeredTask;
	return SUCCEEDED(task->get_Actions( &actionCollection )) &&
		SUCCEEDED(actionCollection->Create( TASK_ACTION_EXEC, &action )) &&
		SUCCEEDED(action->QueryInterface( IID_PPV_ARGS(&execAction) )) &&
		SUCCEEDED(execAction->put_Path(_bstr_t(command.data()))) &&
		SUCCEEDED(execAction->put_Arguments( _bstr_t(L"-task") )) &&
		SUCCEEDED(d->folder->RegisterTaskDefinition(
			_bstr_t(TASK_NAME), task, TASK_CREATE_OR_UPDATE,
			_variant_t(L"SYSTEM"), _variant_t(),
			TASK_LOGON_SERVICE_ACCOUNT, _variant_t(L""), &registeredTask ));
}

int ScheduledUpdateTask::status() const
{
	CPtr<IRegisteredTask> task;
	CPtr<ITaskDefinition> definiton;
	CPtr<ITriggerCollection> triggerCollection;
	CPtr<ITrigger> trigger;
	TASK_TRIGGER_TYPE2 type = TASK_TRIGGER_EVENT;
	if(!d->folder)
		return ScheduledUpdateTask::UNKNOWN;
	if(HRESULT hr = d->folder->GetTask(_bstr_t(TASK_NAME), &task); FAILED(hr))
		return hr == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND) ? ScheduledUpdateTask::REMOVED : ScheduledUpdateTask::UNKNOWN;
	if(FAILED(task->get_Definition(&definiton)) ||
		FAILED(definiton->get_Triggers( &triggerCollection )) ||
		FAILED(triggerCollection->get_Item(1, &trigger)) ||
		FAILED(trigger->get_Type(&type)) )
		return ScheduledUpdateTask::UNKNOWN;

	switch(type)
	{
	case TASK_TRIGGER_WEEKLY: return ScheduledUpdateTask::WEEKLY;
	case TASK_TRIGGER_MONTHLY: return ScheduledUpdateTask::MONTHLY;
	default: return ScheduledUpdateTask::DAILY;
	}
}

bool ScheduledUpdateTask::remove()
{
	if(!d->folder)
		return false;
	HRESULT hr = d->folder->DeleteTask(_bstr_t(TASK_NAME), 0);
	return SUCCEEDED(hr) || hr == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
}
